import BenchmarkSupport
@_spi(Benchmark) import FlowComposition
import FlowDiagnostics
import FlowEngine
import FlowMedia
@_spi(Benchmark) import FlowMetal
import FlowModuleAPI
import FlowModuleHost
import FlowPlayerAPI
import FlowTestSupport
import Foundation

/// Workload counters taken with each `Snapshot`.
struct WorkloadSample {
    /// Frames presented.
    var frames: UInt64
    /// `nil` before the player starts.
    var player: PlayerSample?
}

/// Player state taken with each `Snapshot`.
struct PlayerSample {
    var playback: PlayerStatistics.Playback
    var display: DisplayCounters
    var presenter: OffscreenStatistics.Snapshot
    var planPassCount: Int
    var planRedrawPassCount: Int
    /// `PresentationRecorder.count`.
    var presentations: Int
}

/// One module reselection, nanoseconds.
struct ReselectionTimes {
    /// `modules.disabled` set until the first frame of the new generation is presented.
    var firstFrame: UInt64
    /// Longest interval between presentations of different frames, from the last frame before the switch.
    var stall: UInt64
}

/// Phase times of one start (PERF-02 engine part), nanoseconds from player creation.
struct StartupTimes {
    var activated: UInt64
    var attached: UInt64
    var opened: UInt64
    var firstFrame: UInt64
    var restarted: UInt64
}

/// A node type whose entries make one Frame Graph node of the Metal module's runtime.
private struct MetalFrameNodeType: NodeType {
    let id: String
    let title: LocalizedStringResource = "Benchmark"
    let runtime = Metal4DisplayRuntime.runtimeID
    let parameters: [NodeParameter] = []
    let makeNode: @Sendable () throws -> any Metal4FilterNode

    func make(_ arguments: [String: PropertyValue]) throws -> [any RenderNode] {
        try [makeNode()]
    }
}

/// The shipped player (`FlowComposition`) presenting offscreen through `OffscreenPresenter` (docs/benchmark.md#principles, docs/benchmark.md#infrastructure).
///
/// Call order per run: `prepare()`, `run(for:)` for warmup, operations, the measured window, `finish()`; consecutive
/// calls continue the same session. The main actor runs the player's control plane.
@MainActor
final class PlayerWorkload {
    static let timeout: Duration = .seconds(10)

    let recorder: PresentationRecorder
    /// Wakes `wait` on each player event and the first presented frame.
    private let wakes: AsyncStream<Void>
    private let wake: AsyncStream<Void>.Continuation
    private let url: URL
    private let modules: [ModuleEntry]
    private let properties: [String: PropertyValue]
    private let invertNodes: Int
    private let frameNode: Scenario.FrameNode?
    private let outputSize: PixelSize
    private let headroom: Double
    private let refreshRate: Double
    private let clock = SystemHostClock()
    private var player: FlowPlayer?
    private var surface: OffscreenSurface?
    private var events: ObserverToken?
    private var opened: HostTime?
    private var restarted: HostTime?
    private var ended = false
    private var failure: String?

    init(_ scenario: Scenario) throws(PlaybackError) {
        let modules = FlowModules.all.filter { scenario.modules.contains($0.id) }
        let unknown = Set(scenario.modules).subtracting(modules.map(\.id))
        guard unknown.isEmpty else { throw .workload("unknown modules \(unknown.sorted()); see FlowModules.all") }
        do {
            url = try Corpus.url(for: scenario.corpus)
        } catch {
            throw .corpus(error)
        }
        self.modules = modules
        properties = scenario.properties
        invertNodes = scenario.invertNodes
        frameNode = scenario.frameNode
        outputSize = scenario.outputSize
        headroom = scenario.headroom
        refreshRate = scenario.refreshRate
        let (wakes, wake) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        self.wakes = wakes
        self.wake = wake
        recorder = PresentationRecorder { wake.yield() }
    }

    // MARK: Run

    /// Unmeasured setup: starts the player.
    func prepare() async throws {
        _ = try await start()
    }

    func run(for duration: Duration) async throws {
        try await sleep(duration)
        try checkFailure()
    }

    func perform(_ operation: Scenario.Operation) async throws {
        guard let player else { throw PlaybackError.workload("player not started") }
        let api = player.api
        switch operation {
        case .play:
            try await api.execute(.play)
        case .pause:
            try await api.execute(.pause)
        case .seekFromEnd(let offset):
            guard let duration = api.value(of: .playbackDuration) else { throw PlaybackError.workload("unknown duration") }
            ended = false
            let target = max(duration.seconds - seconds(offset), 0)
            try await api.execute(.seek, SeekRequest(to: MediaTime(seconds: target), mode: .exact))
        case .waitUntilEnded:
            try await wait("end of file") { $0.ended }
        case .settle(let duration):
            try await sleep(duration)
        case .expectFrames(let within):
            let before = presentedFrames
            try await wait("frames within \(within)", timeout: within, poll: .milliseconds(1)) { $0.presentedFrames > before }
        }
        try checkFailure()
    }

    /// `Scenario.Measure.seeks`: nanoseconds from each seek command to the first frame at its target.
    /// Reads the recorder after each `interval` instead of polling, so waiting adds no wakeups.
    func seekLatencies(_ offsets: [Duration], interval: Duration) async throws -> [UInt64] {
        guard let player else { throw PlaybackError.workload("player not started") }
        let api = player.api
        guard let duration = api.value(of: .playbackDuration) else { throw PlaybackError.workload("unknown duration") }
        var result: [UInt64] = []
        result.reserveCapacity(offsets.count)
        for offset in offsets {
            let target = MediaTime(seconds: min(max(api.value(of: .playbackPosition).seconds + seconds(offset), 0), duration.seconds))
            let first = recorder.count
            let sent = clock.now().nanoseconds
            try await api.execute(.seek, SeekRequest(to: target, mode: .exact))
            try await sleep(interval)
            var presented = firstPresent(at: target, since: first)
            if presented == nil {
                try await wait("frame at \(target.seconds) s", poll: .milliseconds(1)) { $0.firstPresent(at: target, since: first) != nil }
                presented = firstPresent(at: target, since: first)
            }
            try checkFailure()
            guard let presented else { throw PlaybackError.workload("no frame at \(target.seconds) s") }
            result.append(presented - sent)
        }
        return result
    }

    /// `Scenario.Measure.reselections`: per switch, nanoseconds from setting `modules.disabled` to the first frame of
    /// the new generation, and the longest time one frame stayed shown around it.
    func reselections(_ values: [[String]], start: Duration, interval: Duration) async throws -> [ReselectionTimes] {
        guard let player else { throw PlaybackError.workload("player not started") }
        let api = player.api
        var result: [ReselectionTimes] = []
        result.reserveCapacity(values.count)
        for (index, disabled) in values.enumerated() {
            try await play(until: start + interval * index)
            let first = recorder.count
            guard let previous = recorder.samples(first - 1..<first).last else { throw PlaybackError.workload("no frame before reselection") }
            let sent = clock.now().nanoseconds
            try api.set(.modulesDisabled, to: disabled)
            try await play(until: start + interval * (index + 1))
            // A redraw of the same frame, e.g. after the display recompiles for the new decoder's format, is still a stall.
            let frames = recorder.samples(first - 1..<recorder.count).reduce(into: [PresentationRecorder.Sample]()) { frames, sample in
                if frames.last.map({ $0.generation != sample.generation || $0.ptsNanoseconds != sample.ptsNanoseconds }) ?? true {
                    frames.append(sample)
                }
            }
            guard let presented = frames.first(where: { $0.generation != previous.generation })?.presentedNanoseconds else {
                throw PlaybackError.workload("no new generation after modules.disabled \(disabled)")
            }
            let stall = zip(frames, frames.dropFirst()).map { $1.presentedNanoseconds - $0.presentedNanoseconds }.max() ?? 0
            result.append(ReselectionTimes(firstFrame: presented - sent, stall: stall))
        }
        return result
    }

    /// Sleeps until the playback position reaches `position`. The clock holds while a switch decodes up to its
    /// position, so a fixed sleep would let later switches drift towards keyframes.
    private func play(until position: Duration) async throws {
        guard let api = player?.api else { throw PlaybackError.workload("player not started") }
        let deadline = ContinuousClock.now + position - .seconds(api.value(of: .playbackPosition).seconds) + Self.timeout
        while true {
            try checkFailure()
            let remaining = seconds(position) - api.value(of: .playbackPosition).seconds
            guard remaining > 0 else { return }
            guard ContinuousClock.now < deadline else { throw PlaybackError.workload("timed out waiting for position \(seconds(position)) s") }
            try await sleep(.seconds(remaining))
        }
    }

    /// Host time of the first frame recorded since index `first` whose PTS is the exact-seek target. Frames of the
    /// previous position are at least one seek offset away, so the tolerance only absorbs the frame grid.
    private func firstPresent(at target: MediaTime, since first: Int) -> UInt64? {
        let targetNanoseconds = target.nanoseconds
        return recorder.samples(first..<recorder.count).first { abs($0.ptsNanoseconds - targetNanoseconds) < 100_000_000 }?.presentedNanoseconds
    }

    func sample() -> WorkloadSample {
        guard let statistics = player?.api.statistics, let display = statistics.display,
              let presenter = surface?.presenter?.statistics.snapshot() else { return WorkloadSample(frames: 0) }
        return WorkloadSample(
            frames: presenter.framesPresented,
            player: PlayerSample(
                playback: statistics.playback,
                display: display,
                presenter: presenter,
                planPassCount: statistics.planPassCount,
                planRedrawPassCount: statistics.planRedrawPassCount,
                presentations: recorder.count
            )
        )
    }

    /// Unmeasured teardown.
    func finish() async {
        await player?.shutdown()
        events = nil
        player = nil
        surface = nil
    }

    // MARK: Start

    /// Registers the node's type and makes it the one entry of `render.frame-nodes`.
    private func add(_ node: Scenario.FrameNode, to player: FlowPlayer) throws {
        let id = "bench.frame-node"
        switch node {
        case .forward:
            let runtime = MockFrameRuntime(id: "bench.forward")
            player.register(runtime, type: MockNodeType(id, runtime: runtime.id))
        case .invert:
            player.register(MetalFrameNodeType(id: id) { try InvertFilterNode() })
        case .interpolate:
            player.register(MetalFrameNodeType(id: id) { try BlendFilterNode(frameRate: FrameRate(60_000, 1001)) })
        }
        try player.api.set(.renderFrameNodes, to: [["type": .string(id)]])
    }

    /// Creates the player, attaches the offscreen surface, loads, and waits for the first frame and `playbackRestart`.
    func start() async throws -> StartupTimes {
        let origin = clock.now()
        let player = try FlowPlayer(modules: modules)
        self.player = player
        let activated = clock.now()

        // After the modules, so `metal.layer` is tried first and declines the offscreen surface.
        player.register(OffscreenPresenterFactory())
        for _ in 0..<invertNodes {
            try player.register(InvertNode())
        }
        if let frameNode { try add(frameNode, to: player) }
        let recorder = recorder
        let surface = OffscreenSurface(size: outputSize, refreshRate: refreshRate, headroom: headroom) { recorder.record($0) }
        self.surface = surface
        events = player.api.onEvent { [weak self] event in self?.handle(event) }
        // Same work as audible playback without the noise.
        try player.api.set(.audioMute, to: true)
        for (name, value) in properties {
            try player.api.set(property: name, to: value)
        }
        try await player.attach(surface.presentationSurface)
        let attached = clock.now()

        try await player.api.execute(.load, LoadRequest(url))
        try await wait("first frame") { $0.recorder.firstPresent != nil && $0.restarted != nil }
        guard let opened, let restarted, let firstFrame = recorder.firstPresent else { throw PlaybackError.workload("start incomplete") }
        func since(_ time: HostTime) -> UInt64 { time.nanoseconds - origin.nanoseconds }
        return StartupTimes(
            activated: since(activated),
            attached: since(attached),
            opened: since(opened),
            firstFrame: firstFrame - origin.nanoseconds,
            restarted: since(restarted)
        )
    }

    private var presentedFrames: UInt64 {
        surface?.presenter?.statistics.snapshot().framesPresented ?? 0
    }

    private func handle(_ event: PlayerEvent) {
        switch event {
        case .fileLoaded:
            if opened == nil { opened = clock.now() }
        case .playbackRestart:
            if restarted == nil { restarted = clock.now() }
        case .endFile(.endOfFile):
            ended = true
        case .endFile(.error(let error)):
            failure = "\(error.code.rawValue): \(error.detail)"
        case .seek, .trackSwitched, .endFile(.stopped):
            break
        }
        wake.yield()
    }

    private func checkFailure() throws(PlaybackError) {
        if let failure { throw .workload("playback failed: \(failure)") }
    }

    /// Re-checks `ready` on each `wake`, or every `poll` for conditions no event signals. `open` measures `start()`,
    /// where polling would add main-actor wakeups. Timestamps come from events and the recorder, not from the wait.
    private func wait(
        _ what: String, timeout: Duration = timeout, poll: Duration? = nil, until ready: (PlayerWorkload) -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        let wake = wake
        let timer = poll == nil ? Task { @concurrent in
            try? await Task.sleep(until: deadline)
            wake.yield()
        } : nil
        defer { timer?.cancel() }
        var wakes = wakes.makeAsyncIterator()
        while !ready(self) {
            try checkFailure()
            guard ContinuousClock.now < deadline else { throw PlaybackError.workload("timed out waiting for \(what)") }
            if let poll {
                try await Task.sleep(for: poll)
            } else {
                _ = await wakes.next()
            }
        }
    }

    /// The default tolerance lets a 10 s sleep overrun by ~0.3 s, lengthening runs and varying window lengths.
    private func sleep(_ duration: Duration) async throws {
        try await Task.sleep(for: duration, tolerance: .zero)
    }
}

/// Signed, unlike `Duration.components` alone.
private func seconds(_ duration: Duration) -> Double {
    Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
}
