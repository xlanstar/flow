import Dispatch
import FlowDiagnostics
import FlowGraph
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import Foundation
import os
import Synchronization

/// A Frame Graph segment that failed: thrown, out of time, or out of step with its input (`FrameTimeValidator`).
struct SegmentFailure: Error, Sendable, Equatable, CustomStringConvertible {
    /// Index in the chain's plan.
    var segment: Int
    /// Short English phrase for the list and logs.
    var reason: String

    var description: String { "segment \(segment): \(reason)" }
}

/// What builds a pipeline's Frame Graph: normalized `render.frame-nodes` entries and the registered node types and
/// runtimes, to compile into a `FramePlan` again without a failed segment.
struct FrameGraphSetup: Sendable {
    var entries: [PropertyObject]
    var types: [any NodeType]
    var runtimes: [any FrameRuntime]
    /// The display runtime's layouts: what the last segment, or without segments the decoder, must output.
    var display: Set<VideoPixelFormat>
    /// `EngineConfiguration.videoFrameHighWater` and the display runtime's `maxFramesInFlight`, for `VideoFrameBudget`.
    var highWater: Int
    var displayFramesInFlight: Int
    var preread: FramePreread

    /// `excluded`: entries left out, with why (`FramePlan.compile`).
    func compile(excluded: [Int: String]) -> FramePlan {
        FramePlan.compile(entries, types: types, runtimes: runtimes, excluded: excluded)
    }

    /// `offPool`, as `NodeType.make` may block: compiled without exclusions.
    func compiled() async -> FramePlan {
        await offPool { [self] in compile(excluded: [:]) }
    }

    func budget(for plan: FramePlan) -> VideoFrameBudget {
        VideoFrameBudget(
            highWater: highWater,
            displayFramesInFlight: displayFramesInFlight,
            segmentInputFrames: plan.segments.map(\.requirements.heldInputFrames)
        )
    }
}

/// One build of a `FramePlan` (docs/architecture/rendering.md#frame-graph): segment `i` pulls segment `i - 1`, the first
/// pulls the root, each through a `SegmentInput`, and the stage pulls `tail`. The inputs check each segment's times and
/// track which segment runs, so a failure, a violation, or a timeout names it.
final class FrameChain: Sendable {
    let plan: FramePlan
    /// The root's spec it was built for.
    let input: StreamSpec
    let root: RootFrameQueue
    /// Made from `plan.segments`, first to last.
    let segments: [any FrameSource]
    /// What the stage pulls: the last segment's output, or without segments the root's.
    let tail: SegmentInput
    let state: FrameChainState
    /// Frames the stage reads ahead into the `FrameQueue` for its output (`FramePreread`).
    let prereadFrames: Int

    private init(
        plan: FramePlan, input: StreamSpec, root: RootFrameQueue, segments: [any FrameSource], tail: SegmentInput, state: FrameChainState,
        prereadFrames: Int
    ) {
        self.plan = plan
        self.input = input
        self.root = root
        self.segments = segments
        self.tail = tail
        self.state = state
        self.prereadFrames = prereadFrames
    }

    /// The Frame Graph's output, which the display compiles for and syncs to.
    var output: StreamSpec { tail.spec }

    /// Root first, then each segment in order (docs/architecture/rendering.md#frame-graph), for `seek`'s generation. Only
    /// the last segment learns the landing: the frames before it of the others are its input.
    func reset(to seek: SeekEpoch) {
        root.start(seek.generation, spec: input)
        for (index, segment) in segments.enumerated() {
            segment.reset(landing: index == segments.count - 1 && seek.landing.selectsFrame ? seek.target : nil)
        }
        state.reset()
    }

    /// What `build` made.
    enum Built: Sendable {
        case chain(FrameChain, excluded: [Int: String])
        /// The first segment of the plan compiled without `excluded`, or without segments the display, does not take the
        /// root's layout: the decoder is to be replaced by one that outputs what it takes
        /// (docs/architecture/rendering.md#frame-graph).
        case needsDecoder(excluded: [Int: String])
    }

    /// Off the cooperative pool, as `makeSegment` may block. Compiles `setup` without the entries in `excluded` and
    /// makes each segment on `root`; a segment whose `makeSegment` throws or runs past `timeout`, or whose output layout
    /// does not fit, goes into the exclusions with why and the plan compiles again, so its neighbors may merge. A
    /// `makeSegment` past `timeout` is not waited for: its build is abandoned, and releases what it made once the call
    /// returns. Stops at a first segment, or without one the display, that does not take the root's layout.
    static func build(_ setup: FrameGraphSetup, root: RootFrameQueue, excluded: [Int: String], timeout: Duration) async -> Built {
        var excluded = excluded
        while true {
            let build = FrameChainBuild(excluded: excluded, timeout: timeout)
            switch await build.run({ make(setup, root: root, in: build) }) {
            case .built(let chain, let built):
                return .chain(chain, excluded: built)
            case .needsDecoder(let built):
                return .needsDecoder(excluded: built)
            case .expired(let segment, let built):
                let reason = "not built within \(timeout)"
                FlowLog.engine.publish(.error, "frame segment \(segment.runtime.id) skipped: \(reason)")
                excluded = built
                for entry in segment.entries {
                    excluded[entry] = reason
                }
            }
        }
    }

    /// Background; may block in `makeSegment`. `nil` once `build` is abandoned.
    private static func make(_ setup: FrameGraphSetup, root: RootFrameQueue, in build: FrameChainBuild) -> FrameChainBuild.Made? {
        let input = root.spec
        while true {
            let plan = setup.compile(excluded: build.excluded)
            let budget = setup.budget(for: plan)
            let state = FrameChainState(plan.segments.map { FrameTimeValidator(heldInputFrames: $0.requirements.heldInputFrames) })
            var upstream: any FrameSource = root
            // The input of the segment `upstream` is the output of; `nil` for the root.
            var upstreamInput: SegmentInput?
            var segments: [any FrameSource] = []
            var skip: (segment: FramePlan.Segment, reason: String)?
            for (index, segment) in plan.segments.enumerated() {
                let source = SegmentInput(index, upstream: upstream, input: upstreamInput, state: state)
                // A later segment's input was checked as the output of the one before.
                if index == 0, !segment.requirements.pixelFormats.contains(source.spec.pixelFormat) { return .needsDecoder }
                guard build.willMake(segment) else { return nil }
                let made = Result { () throws -> any FrameSource in
                    try segment.runtime.makeSegment(segment.renderNodes, input: source, maxHeldFrames: budget.segmentHeldFrames[index])
                }
                guard build.didMake() else { return nil }
                let output: any FrameSource
                do {
                    output = try made.get()
                } catch {
                    skip = (segment, String(describing: error))
                    break
                }
                if let problem = plan.outputProblem(ofSegment: index, output: output.spec.pixelFormat, display: setup.display) {
                    skip = (segment, problem)
                    break
                }
                segments.append(output)
                upstream = output
                upstreamInput = source
            }
            guard let skip else {
                // Without segments the root's frames go to the display.
                if plan.segments.isEmpty, !setup.display.contains(input.pixelFormat) { return .needsDecoder }
                let tail = SegmentInput(plan.segments.count, upstream: upstream, input: upstreamInput, state: state)
                let preread = setup.preread.frames(for: tail.spec)
                return .chain(FrameChain(plan: plan, input: input, root: root, segments: segments, tail: tail, state: state, prereadFrames: preread))
            }
            FlowLog.engine.publish(.error, "frame segment \(skip.segment.runtime.id) skipped: \(skip.reason)")
            build.exclude(skip.segment.entries, reason: skip.reason)
        }
    }
}

/// One `FrameChain.build` attempt, run on a GCD global queue, and its caller, who stops waiting for a `makeSegment`
/// past the time limit.
private final class FrameChainBuild: Sendable {
    /// What an attempt that was not abandoned made.
    enum Made: Sendable {
        case chain(FrameChain)
        /// The first segment does not take the root's layout.
        case needsDecoder
    }

    enum Outcome: Sendable {
        case built(FrameChain, excluded: [Int: String])
        case needsDecoder(excluded: [Int: String])
        /// `segment`'s `makeSegment` ran past the limit; the attempt is abandoned.
        case expired(FramePlan.Segment, excluded: [Int: String])
    }

    private struct State {
        var excluded: [Int: String]
        /// The segment in `makeSegment`, and which of the attempt's calls it is.
        var making: (segment: FramePlan.Segment, call: Int)?
        var calls = 0
        /// `nil` once resumed: the attempt has ended, or was abandoned.
        var waiter: CheckedContinuation<Outcome, Never>?
    }

    private let state: Mutex<State>
    private let timeout: Duration

    init(excluded: [Int: String], timeout: Duration) {
        state = Mutex(State(excluded: excluded))
        self.timeout = timeout
    }

    /// Runs `make` off the cooperative pool (docs/architecture/rendering.md#frame-graph): not a shared serial queue, so
    /// one stage's blocked `makeSegment` does not hold up another media's builds.
    func run(_ make: @escaping @Sendable () -> Made?) async -> Outcome {
        await withCheckedContinuation { continuation in
            state.withLock { $0.waiter = continuation }
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                guard let made = make() else { return }
                let (waiter, excluded) = state.withLock { state in
                    defer { state.waiter = nil }
                    return (state.waiter, state.excluded)
                }
                switch made {
                case .chain(let chain): waiter?.resume(returning: .built(chain, excluded: excluded))
                case .needsDecoder: waiter?.resume(returning: .needsDecoder(excluded: excluded))
                }
            }
        }
    }

    var excluded: [Int: String] { state.withLock { $0.excluded } }

    func exclude(_ entries: [Int], reason: String) {
        state.withLock { state in
            for entry in entries {
                state.excluded[entry] = reason
            }
        }
    }

    /// `segment`'s `makeSegment` starts, timed from now; `false` if the attempt was abandoned.
    func willMake(_ segment: FramePlan.Segment) -> Bool {
        let call = state.withLock { state -> Int? in
            guard state.waiter != nil else { return nil }
            state.calls += 1
            state.making = (segment, state.calls)
            return state.calls
        }
        guard let call else { return false }
        // Uptime, like the pulls' suspending clock: a Mac asleep mid-build does not time it out.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout / .seconds(1)) { [self] in
            expire(call)
        }
        return true
    }

    /// The `makeSegment` call returned; `false` if the attempt was abandoned meanwhile.
    func didMake() -> Bool {
        state.withLock { state in
            state.making = nil
            return state.waiter != nil
        }
    }

    /// Abandons the attempt if `call` is still in `makeSegment`.
    private func expire(_ call: Int) {
        let expired = state.withLock { state -> (CheckedContinuation<Outcome, Never>, Outcome)? in
            guard let making = state.making, making.call == call, let waiter = state.waiter else { return nil }
            state.waiter = nil
            return (waiter, .expired(making.segment, excluded: state.excluded))
        }
        guard let (waiter, outcome) = expired else { return }
        waiter.resume(returning: outcome)
    }
}

/// The input of segment `index`, or with `index` past the last segment the stage's: pulls `upstream` (segment
/// `index - 1`, or the root) and checks its times. One `next()` at a time, from the stage's task.
final class SegmentInput: FrameSource {
    let index: Int
    let upstream: any FrameSource
    /// The input of the segment `upstream` is; `nil` when `upstream` is the root.
    private let input: SegmentInput?
    private let state: FrameChainState

    init(_ index: Int, upstream: any FrameSource, input: SegmentInput? = nil, state: FrameChainState) {
        self.index = index
        self.upstream = upstream
        self.input = input
        self.state = state
    }

    /// `upstream`'s, with its input's `timeGrid` if the segment kept the frame rate and none if it changed it: frames of a
    /// segment that retimes leave the grid (docs/architecture/engine.md#core-protocols).
    var spec: StreamSpec {
        var spec = upstream.spec
        if let input {
            let inputSpec = input.spec
            spec.timeGrid = spec.frameRate == inputSpec.frameRate ? inputSpec.timeGrid : nil
        }
        return spec
    }

    func next() async throws -> VideoFrame? {
        state.enter(index)
        let frame: VideoFrame?
        do {
            frame = try await upstream.next()
        } catch {
            state.leave(index)
            throw state.failure(from: index - 1, error)
        }
        state.leave(index)
        try state.check(frame, from: index - 1)
        return frame
    }

    /// The stage resets every source itself, root first.
    func reset() {}
}

/// A segment's frames out and time in its `next()`, its input's excluded (`PlayerStatistics.FrameSegment`).
struct SegmentCounters: Sendable, Equatable {
    var outputFrames: UInt64 = 0
    /// Suspending time, as the time limits.
    var time = Duration.zero

    static func + (lhs: Self, rhs: Self) -> Self {
        SegmentCounters(outputFrames: lhs.outputFrames + rhs.outputFrames, time: lhs.time + rhs.time)
    }

    static func += (lhs: inout Self, rhs: Self) {
        lhs = lhs + rhs
    }
}

/// What a chain's inputs share: the segments' time checks, which segment runs, its counters, and the first failure.
final class FrameChainState: Sendable {
    private struct State {
        var validators: [FrameTimeValidator]
        var counters: [SegmentCounters]
        /// The segment running its own code, `-1` while the first waits for the root, the segment count while the stage
        /// runs.
        var running = 0
        /// When `running` last changed in the pull in progress.
        var since: SuspendingClock.Instant?
        var failure: SegmentFailure?
        /// The stage's pull: when it started and its time limit. Suspending time, so a Mac asleep mid-pull does not
        /// time it out.
        var pull: (start: SuspendingClock.Instant, limit: Duration)?
        /// Time in the pull spent waiting for the root, which counts toward no segment.
        var rootWait = Duration.zero
        var rootWaitStart: SuspendingClock.Instant?

        /// A segment's time runs.
        var isTiming: Bool { pull != nil && rootWaitStart == nil }

        /// Counts the time since the last change toward the segment that ran, and `segment` runs from now on.
        mutating func run(_ segment: Int, at now: SuspendingClock.Instant) {
            if let since, counters.indices.contains(running) { counters[running].time += now - since }
            if since != nil { since = now }
            running = segment
        }
    }

    private let state: Mutex<State>
    /// The watchdog waits on it while no segment's time runs, instead of polling.
    let timing = TaskWakeup()

    init(_ validators: [FrameTimeValidator]) {
        state = Mutex(State(validators: validators, counters: Array(repeating: SegmentCounters(), count: validators.count)))
    }

    /// Each segment's, first to last; they only grow.
    var counters: [SegmentCounters] { state.withLock { $0.counters } }

    /// The first failure since the last `reset()`.
    var failure: SegmentFailure? { state.withLock { $0.failure } }

    func reset() {
        state.withLock { state in
            for index in state.validators.indices {
                state.validators[index].reset()
            }
            state.failure = nil
            state.pull = nil
            state.since = nil
        }
    }

    /// Records `failure` unless one is already: the first is the cause, later ones its effects.
    @discardableResult
    func fail(_ failure: SegmentFailure) -> SegmentFailure {
        state.withLock { state in
            if state.failure == nil { state.failure = failure }
            return state.failure ?? failure
        }
    }

    // MARK: Inputs

    /// Input `index` asks its upstream: that one runs, or the root.
    fileprivate func enter(_ index: Int) {
        state.withLock { state in
            let now = SuspendingClock.now
            state.run(index - 1, at: now)
            if index == 0 { state.rootWaitStart = now }
        }
    }

    /// The upstream returned: the segment of input `index` runs again.
    fileprivate func leave(_ index: Int) {
        state.withLock { state in
            let now = SuspendingClock.now
            state.run(index, at: now)
            if index == 0, let start = state.rootWaitStart {
                state.rootWait += now - start
                state.rootWaitStart = nil
            }
        }
        if index == 0 { timing.signal() }
    }

    /// What input `index + 1` throws for `error` from segment `segment` (`-1`: the root): a cancellation stays one;
    /// otherwise the first failure recorded.
    fileprivate func failure(from segment: Int, _ error: any Error) -> any Error {
        if error is CancellationError || Task.isCancelled || segment < 0 { return error }
        return fail(SegmentFailure(segment: segment, reason: String(describing: error)))
    }

    /// Checks `frame` (`nil`: the end) that `segment` returned against its input, and counts it as the next segment's
    /// input.
    fileprivate func check(_ frame: VideoFrame?, from segment: Int) throws {
        let violation: SegmentFailure? = state.withLock { state in
            if segment >= 0 {
                let found = if let frame {
                    state.validators[segment].output(pts: frame.pts, duration: frame.duration)
                } else {
                    state.validators[segment].finish()
                }
                if let found { return SegmentFailure(segment: segment, reason: found.description) }
            }
            if frame != nil, segment >= 0 { state.counters[segment].outputFrames += 1 }
            if let frame, segment + 1 < state.validators.count {
                state.validators[segment + 1].input(pts: frame.pts, duration: frame.duration)
            }
            return nil
        }
        if let violation { throw fail(violation) }
    }

    // MARK: Timeout

    /// The stage pulls the tail, allowing the segments `limit` of their own time.
    func beginPull(limit: Duration) {
        state.withLock { state in
            let now = SuspendingClock.now
            state.pull = (now, limit)
            state.since = now
            state.running = state.validators.count
            state.rootWait = .zero
            state.rootWaitStart = nil
        }
        timing.signal()
    }

    func endPull() {
        state.withLock { state in
            state.run(state.validators.count, at: .now)
            state.since = nil
            state.pull = nil
        }
    }

    var isTiming: Bool { state.withLock { $0.isTiming } }

    enum Deadline: Equatable {
        /// No segment's time runs: wait on `timing`.
        case idle
        /// Check again after this long.
        case wait(Duration)
        /// A segment ran past the pull's limit; `failure` has it.
        case expired
    }

    /// Where the pull in progress stands. Fails the segment running past the limit under the same lock as `endPull`, so
    /// a pull that has just returned is never blamed.
    func checkDeadline() -> Deadline {
        state.withLock { state in
            guard let pull = state.pull, state.rootWaitStart == nil else { return .idle }
            let remaining = pull.limit - (.now - pull.start - state.rootWait)
            guard remaining <= .zero, state.validators.indices.contains(state.running) else { return .wait(max(remaining, .milliseconds(1))) }
            if state.failure == nil { state.failure = SegmentFailure(segment: state.running, reason: "no frame within \(pull.limit)") }
            return .expired
        }
    }
}
