import FlowDiagnostics
import FlowGraph
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import os
import Synchronization

/// Runs a media's Frame Graph (docs/architecture/rendering.md#frame-graph): for each seek generation, resets its chain
/// root first and pulls the chain's output on a task, through the seek's landing into the `FrameQueue`. The task stops at
/// the queue's high water until the Render thread takes it down to the low water (`FrameQueue.waitForRefill`). A segment
/// that throws, runs past its time limit, or breaks its time checks is bypassed: the chain is built again without it and
/// `onRebuilt` asks the control plane to decode again from the position, as after a decoder fallback. Until it has
/// (`FrameGraphRebuild.applied`), no newer generation is pulled, so none reaches a display compiled for the old chain's
/// output.
///
/// Not a hot path: tasks, locks, and allocations are fine here. A segment must return soon after its task is cancelled;
/// a seek waits for it.
final class FrameGraphStage: PipelineStage, Sendable {
    /// Limits on a pull's own time in the segments, not counting the wait for decoded frames.
    struct Timeouts: Sendable {
        /// The first frame of a generation: may include building state such as evaluating a script.
        var firstFrame: Duration
        var frame: Duration

        init(_ configuration: EngineConfiguration) {
            firstFrame = .seconds(configuration.frameGraphFirstFrameTimeout)
            frame = .seconds(configuration.frameGraphFrameTimeout)
        }
    }

    private struct State {
        var chain: FrameChain
        var setup: FrameGraphSetup
        /// Entries left out of the plan, with why; a bypass adds to them.
        var excluded: [Int: String]
        /// Bumped by `replace`, so a rebuild that started before it is dropped.
        var version = 0
        /// Since the last `replace`: what earlier chains' segments counted, by their entries, and the segments bypassed
        /// (`PlayerStatistics.frameSegments`).
        var carried: [[Int]: SegmentCounters] = [:]
        var bypassed: [(entries: [Int], segment: PlayerStatistics.FrameSegment)] = []
        /// `onRebuilt` calls the control plane has not applied yet.
        var unappliedRebuilds = 0

        /// Before `chain` is replaced by one built again: its segments' counters carry over to the same entries'.
        mutating func carry(_ chain: FrameChain) {
            for (segment, counters) in zip(chain.plan.segments, chain.state.counters) {
                carried[segment.entries, default: SegmentCounters()] += counters
            }
        }
        var stopping = false
        /// A pull task ended by itself (the generation's end, a failure).
        var runEnded = false
        var supervisor: Task<Void, Never>?
    }

    let root: RootFrameQueue
    private let landing: SeekLandingFilter<FrameQueueWriter>
    private let queue: FrameQueue
    private let shared: PlaybackAtomics
    /// `FramePreread.batch`.
    private let refillBatch: Int
    private let timeouts: Timeouts
    private let onRebuilt: @Sendable (FrameGraphRebuild) -> Void
    /// The supervisor waits on it for a seek, a stop, or a pull task's end.
    private let wakeup = TaskWakeup()
    private let state: Mutex<State>

    /// - Parameters:
    ///   - chain: Built from `setup` on `root` without the entries in `excluded`.
    ///   - onRebuilt: The chain was built again; unless a newer generation started since the one it names, decode
    ///     again from the position in a new generation.
    init(
        chain: FrameChain,
        setup: FrameGraphSetup,
        excluded: [Int: String],
        landing: SeekLandingFilter<FrameQueueWriter>,
        shared: PlaybackAtomics,
        configuration: EngineConfiguration,
        onRebuilt: @escaping @Sendable (FrameGraphRebuild) -> Void
    ) {
        root = chain.root
        self.landing = landing
        queue = landing.writer.queue
        self.shared = shared
        refillBatch = FramePreread(configuration).batch
        timeouts = Timeouts(configuration)
        self.onRebuilt = onRebuilt
        state = Mutex(State(chain: chain, setup: setup, excluded: excluded))
    }

    /// The Frame Graph's output, which the display compiles for and syncs to (`StreamSpec.frameRate`).
    var output: StreamSpec { state.withLock { $0.chain.output } }

    /// The plan running, with what was left out and why.
    var plan: FramePlan { state.withLock { $0.chain.plan } }

    /// Frames it reads ahead into the `FrameQueue` for the running chain's output.
    var prereadFrames: Int { state.withLock { $0.chain.prereadFrames } }

    /// What the chain is built from, and the entries left out of it with why.
    var setup: (setup: FrameGraphSetup, excluded: [Int: String]) { state.withLock { ($0.setup, $0.excluded) } }

    /// Control plane: the decoder's output changed (a fallback); the chain is built again before the next generation.
    func setInput(_ spec: StreamSpec) {
        root.setSpec(spec)
    }

    /// Control plane: `render.frame-nodes` changed to `setup`, of which `chain` was built on `root` without `excluded`.
    /// The current chain runs until the control plane starts a new generation, which pulls `chain`.
    func replace(chain: FrameChain, setup: FrameGraphSetup, excluded: [Int: String]) {
        state.withLock { state in
            state.chain = chain
            state.setup = setup
            state.excluded = excluded
            state.version += 1
            state.carried = [:]
            state.bypassed = []
        }
    }

    /// Control plane, before `start()`: this stage replaces `previous` for the same `render.frame-nodes` (a decoder
    /// replaced for its first segment), so its statistics go on from `previous`'s.
    func carryStatistics(from previous: FrameGraphStage) {
        let old = previous.state.withLock { $0 }
        state.withLock { state in
            state.carried = old.carried
            state.carry(old.chain)
            state.bypassed = old.bypassed
        }
    }

    /// Notices a seek: the generation in progress stops, and the next one starts.
    func wake() {
        wakeup.signal()
    }

    // MARK: PipelineStage

    var threadID: UInt64? { nil }

    func start() {
        let supervisor = Task(priority: .userInitiated) { [self] in await supervise() }
        state.withLock { $0.supervisor = supervisor }
    }

    func requestStop() {
        state.withLock { $0.stopping = true }
        wakeup.signal()
    }

    nonisolated(nonsending) func join() async {
        await state.withLock { $0.supervisor }?.value
    }

    // MARK: Statistics

    /// `PlayerStatistics.frameSegments` and `nodes`: the running segments with what earlier chains' segments of the same
    /// entries counted, and those bypassed, by their first entry; nodes of the `render.frame-nodes` the chain was built
    /// from, those of a bypassed segment in its row.
    func statistics() -> (segments: [PlayerStatistics.FrameSegment], nodes: [PlayerStatistics.NodeStatus]) {
        let current = state.withLock { $0 }
        let entries = current.setup.entries
        let chain = current.chain
        let counters = chain.state.counters
        var rows = current.bypassed
        for (index, segment) in chain.plan.segments.enumerated() {
            let total = counters[index] + current.carried[segment.entries, default: SegmentCounters()]
            let frameRate = chain.segments.indices.contains(index) ? chain.segments[index].spec.frameRate : nil
            rows.append((segment.entries, PlayerStatistics.FrameSegment(segment, nil, total, frameRate: frameRate)))
        }
        // Entries are distinct: a bypassed segment's are left out of the running ones.
        rows.sort { ($0.entries.first ?? 0) < ($1.entries.first ?? 0) }
        let row = chain.plan.segments.map { segment in rows.firstIndex { $0.entries == segment.entries } }
        let nodes = chain.plan.nodeStatuses(entries: entries) { row[$0] }.map { status in
            guard status.segment == nil, case .frame(let entry) = status.position else { return status }
            var status = status
            status.segment = rows.firstIndex { $0.segment.bypassReason != nil && $0.entries.contains(entry) }
            return status
        }
        return (rows.map(\.segment), nodes)
    }

    // MARK: Supervisor

    /// One generation at a time: a newer one cancels the pull task, waits for it, resets the chain, and starts another.
    private func supervise() async {
        var run: Task<Void, Never>?
        /// The generation the pull task serves or served; after a failure, a newer one starts.
        var served: Generation?
        while true {
            await wakeup.wait {
                state.withLock { $0.stopping || $0.runEnded || ($0.unappliedRebuilds == 0 && shared.currentGeneration != served) }
            }
            let (stopping, runEnded) = state.withLock { state in
                defer { state.runEnded = false }
                return (state.stopping, state.runEnded)
            }
            if stopping { break }
            if runEnded, let ended = run {
                await ended.value
                run = nil
                // After a seek a segment may fail on what the seek cut short; one that does fail fails again.
                let chain = state.withLock { $0.chain }
                if let failure = chain.state.failure, let served, served == shared.currentGeneration {
                    await bypass(failure, of: chain, in: served)
                }
                continue
            }
            if let previous = run {
                previous.cancel()
                await previous.value
                run = nil
                state.withLock { $0.runEnded = false }
            }
            let seek = shared.seek
            if root.spec != state.withLock({ $0.chain.input }) {
                // Named for the generation served before, so the control plane only follows the new output, and this
                // one then starts on the new chain; before any, it decodes again from the position.
                let previous = served ?? seek.generation
                served = previous
                await rebuild(in: previous, reason: "the decoder's output changed")
                continue
            }
            served = seek.generation
            run = await startRun(seek)
        }
        run?.cancel()
        await run?.value
    }

    /// Resets the chain for `seek`'s generation, off the cooperative pool as a segment's `reset` may rebuild state (a VS
    /// graph), and pulls it on a new task.
    private func startRun(_ seek: SeekEpoch) async -> Task<Void, Never> {
        let chain = state.withLock { $0.chain }
        await offPool { chain.reset(to: seek.generation) }
        landing.reset()
        return Task(priority: .userInitiated) { [self] in
            await withTaskGroup { group in
                group.addTask { await self.pull(chain, seek: seek) }
                group.addTask { await self.watch(chain) }
                await group.next()
                group.cancelAll()
            }
            state.withLock { $0.runEnded = true }
            wakeup.signal()
        }
    }

    /// Writes the chain's frames through the landing until the generation ends, a segment fails, or the task is
    /// cancelled; a failure is in `chain.state`.
    private func pull(_ chain: FrameChain, seek: SeekEpoch) async {
        var limit = timeouts.firstFrame
        do {
            while true {
                await queue.waitForRefill(highWater: chain.prereadFrames, lowWater: chain.prereadFrames - refillBatch)
                try Task.checkCancellation()
                chain.state.beginPull(limit: limit)
                let frame = try await chain.tail.next()
                chain.state.endPull()
                guard let frame else {
                    landing.finish(seek.generation)
                    return
                }
                limit = timeouts.frame
                landing.push(frame, seek: seek)
            }
        } catch {
            chain.state.endPull()
        }
    }

    /// Fails the segment running past the pull's limit; returns then, or when cancelled.
    private func watch(_ chain: FrameChain) async {
        while !Task.isCancelled {
            switch chain.state.checkDeadline() {
            case .idle:
                await chain.state.timing.wait { chain.state.isTiming }
            case .wait(let duration):
                // At most a frame's limit: a pull that begins meanwhile has that limit, so its deadline is never missed
                // while sleeping out the first frame's longer one.
                try? await Task.sleep(for: min(duration, timeouts.frame), clock: .suspending)
            case .expired:
                return
            }
        }
    }

    // MARK: Bypass

    /// docs/architecture/rendering.md#frame-graph: leaves the failed segment of `chain`, pulled for `generation`, out,
    /// builds the chain again, and asks for a new generation from the position. Not if the chain was replaced meanwhile.
    private func bypass(_ failure: SegmentFailure, of chain: FrameChain, in generation: Generation) async {
        let plan = chain.plan
        guard plan.segments.indices.contains(failure.segment) else { return }
        let segment = plan.segments[failure.segment]
        let counters = chain.state.counters[failure.segment]
        let frameRate = chain.segments.indices.contains(failure.segment) ? chain.segments[failure.segment].spec.frameRate : nil
        let current = state.withLock { state in
            guard state.chain === chain else { return false }
            for entry in segment.entries {
                state.excluded[entry] = failure.reason
            }
            let total = counters + state.carried[segment.entries, default: SegmentCounters()]
            let row = PlayerStatistics.FrameSegment(segment, failure.reason, total, frameRate: frameRate)
            state.bypassed.append((segment.entries, row))
            return true
        }
        guard current else { return }
        FlowLog.engine.publish(.error, "frame segment \(segment.runtime.id) bypassed: \(failure.reason)")
        await rebuild(in: generation, reason: "\(segment.runtime.id) bypassed: \(failure.reason)")
    }

    /// Builds the chain again, a `makeSegment` past the first frame's limit left out (`FrameChain.build`), while serving
    /// `generation`; until the control plane applies it, nothing is pulled.
    private func rebuild(in generation: Generation, reason: String) async {
        let current = state.withLock { $0 }
        // Unloading: no new segments, and no new generation to ask for.
        guard !current.stopping else { return }
        let built = await FrameChain.build(current.setup, root: root, excluded: current.excluded, timeout: timeouts.firstFrame)
        // Replaced meanwhile: the control plane starts the new chain's generation itself.
        let applied = state.withLock { state in
            guard state.version == current.version, !state.stopping else { return false }
            switch built {
            case .chain(let chain, let excluded):
                state.carry(state.chain)
                state.chain = chain
                state.excluded = excluded
            case .needsDecoder(let excluded):
                // The old chain stays, never pulled again: the control plane replaces this stage.
                state.excluded = excluded
            }
            state.unappliedRebuilds += 1
            return true
        }
        guard applied else { return }
        let needsDecoder = if case .needsDecoder = built { true } else { false }
        let done: @Sendable () -> Void = { [weak self] in self?.rebuildApplied() }
        onRebuilt(FrameGraphRebuild(generation: generation, reason: reason, needsDecoder: needsDecoder, stage: ObjectIdentifier(self), applied: done))
    }

    /// The control plane applied an `onRebuilt` call: the display follows `output`, and a newer generation is pulled.
    private func rebuildApplied() {
        state.withLock { state in
            assert(state.unappliedRebuilds > 0, "Each rebuild is applied once")
            // Never below 0 in release, which would hold every later generation.
            state.unappliedRebuilds = max(state.unappliedRebuilds - 1, 0)
        }
        wakeup.signal()
    }
}

/// `FrameGraphStage` built its chain again while serving `generation` (docs/architecture/rendering.md#frame-graph).
struct FrameGraphRebuild: Sendable {
    let generation: Generation
    let reason: String
    /// The new first segment does not take the decoder's layout: the stage is to be replaced by a path whose decoder
    /// outputs what it takes.
    let needsDecoder: Bool
    /// The stage that built it.
    let stage: ObjectIdentifier
    /// Call once the display follows the new output; until then the stage pulls no newer generation.
    let applied: @Sendable () -> Void
}

extension PlayerStatistics.FrameSegment {
    init(_ segment: FramePlan.Segment, _ bypassReason: String?, _ counters: SegmentCounters, frameRate: FrameRate?) {
        let (seconds, attoseconds) = counters.time.components
        self.init(
            runtime: segment.runtime.id.rawValue,
            nodes: segment.nodes.map(\.node.descriptor.id),
            bypassReason: bypassReason,
            outputFrames: counters.outputFrames,
            time: UInt64(max(seconds, 0)) * 1_000_000_000 + UInt64(max(attoseconds, 0) / 1_000_000_000),
            frameRate: frameRate
        )
    }
}

extension FramePlan {
    /// `PlayerStatistics.nodes` of `entries`, `render.frame-nodes`: each kept node in the `frameSegments` row
    /// `row(segment)` gives, and each entry or node left out with why, in entry order.
    func nodeStatuses(entries: [PropertyObject], row: (Int) -> Int?) -> [PlayerStatistics.NodeStatus] {
        func type(of entry: Int) -> String? {
            if entries.indices.contains(entry), case .string(let type) = entries[entry]["type"] { type } else { nil }
        }
        var statuses: [(entry: Int, status: PlayerStatistics.NodeStatus)] = []
        for (index, segment) in segments.enumerated() {
            for node in segment.nodes {
                let status = PlayerStatistics.NodeStatus(
                    id: node.node.descriptor.id, position: .frame(entry: node.entry), type: type(of: node.entry), segment: row(index)
                )
                statuses.append((node.entry, status))
            }
        }
        for skip in skipped {
            let type = type(of: skip.entry)
            let status = PlayerStatistics.NodeStatus(id: type ?? "", position: .frame(entry: skip.entry), type: type, skippedReason: skip.reason)
            statuses.append((skip.entry, status))
        }
        // Stable: a kept node before an entry's left-out ones.
        return statuses.enumerated().sorted { ($0.element.entry, $0.offset) < ($1.element.entry, $1.offset) }.map(\.element.status)
    }
}
