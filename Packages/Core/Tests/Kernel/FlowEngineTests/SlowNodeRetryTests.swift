@testable import FlowEngine
import FlowComponents
import FlowController
import FlowGraph
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import Synchronization
import Testing

/// PIPE-09: a node bypassed for its GPU time runs again by itself (docs/architecture/rendering.md#compilation). `Film` plays
/// without real time; the session's part, that only playing time counts, runs on a virtual clock.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct SlowNodeRetryTests {
    /// A 24p film on a GPU that takes `cost` milliseconds per frame for each node by id, polled as `PlaybackMonitor` does.
    @MainActor
    final class Film {
        static let pollInterval = 0.25
        static let frameTime = 1.0 / 24

        let runtime = MockDisplayRuntime()
        let compiler: DisplayCompiler
        var cost: [String: Double] = [:]
        var target = DisplayCompilerTests.target
        /// Of playing time, in seconds.
        private(set) var time = 0.0
        /// When the nodes the plan runs changed, and to which.
        private(set) var changes: [(time: Double, nodes: [String])] = []
        /// Frames that took longer than they show.
        private(set) var slowFrames = 0
        private var pipelines = 0
        /// Frames the current pipeline timed.
        private var frames = 0.0
        /// Milliseconds a pipeline's first frame takes on top.
        var firstFrameCost = 0.0

        init(_ nodes: [DisplayNodes.Node]) throws {
            let presenter = try MockPresenterFactory().make(PresentationSurface(NSObject()), client: DisplayCompilerTests.Client())
            compiler = try DisplayCompiler(
                source: StreamSpec(video: DisplayCompilerTests.video, pixelFormat: .nv12),
                nodes: nodes, runtime: runtime, connection: runtime.connect(presenter)
            )
            try compile()
        }

        var running: [String] { compiler.plan.map(DisplayNodeTests.nodeIDs) ?? [] }
        var reasons: [String?] { compiler.nodeStatuses.map(\.bypassReason) }

        func compile() throws {
            let before = changes.last?.nodes
            _ = try compiler.compile(for: target, overlays: false)
            if running != before { changes.append((time, running)) }
        }

        func play(_ seconds: Double) throws {
            let end = time + seconds
            while time < end {
                try poll()
            }
        }

        private func poll() throws {
            guard let plan = compiler.plan else { return }
            let made = runtime.plans.withLock(\.count)
            if made != pipelines { (pipelines, frames) = (made, 0) }
            let costs = plan.passes.map { pass in
                let id = if case .node(let pass) = pass { pass.node.id } else { "" }
                return cost[id, default: 0.1] / 1000
            }
            let total = costs.reduce(0, +)
            let drawn = Self.pollInterval / max(total, Self.frameTime)
            // One is timed at a time, with up to 3 in flight once the GPU falls behind.
            frames += total > Self.frameTime ? drawn / 3 : drawn
            if total > Self.frameTime { slowFrames += Int(drawn.rounded(.up)) }
            // Unless slow, one in 16 after the first.
            let timed = total > Self.frameTime ? UInt64(frames) : UInt64((frames / 16).rounded(.up))
            let first = UInt64(firstFrameCost * 1e6)
            runtime.passTimes.withLock { times in
                times = costs.map { cost in
                    let nanoseconds = UInt64(cost * 1e9)
                    return DisplayPassTime(frames: timed, time: timed * nanoseconds + first, recentMinimum: timed < 8 ? 0 : nanoseconds)
                }
            }
            time += Self.pollInterval
            let limit = UInt64(Self.frameTime * 1e9)
            if compiler.bypassSlowNodes(limit: limit) || compiler.retrySlowNodes(after: Self.pollInterval) { try compile() }
        }
    }

    static func instance(_ entry: Int, _ type: String, passes: Int = 1, strength: Double = 1) -> [DisplayNodes.Node] {
        (0..<passes).map { _ in
            DisplayNodes.Node(
                MockShaderNode(type, at: .main), instance: .init(entry: entry, type: type, arguments: ["strength": .double(strength)])
            )
        }
    }

    @Test("Bypassed while the GPU was throttled, a node runs again, all its passes at once, and stays")
    func returnsOnceTheGPURecovers() throws {
        let film = try Film(Self.instance(0, "a4k", passes: 3))
        try film.play(60)
        #expect(film.changes.count == 1 && film.runtime.plans.withLock(\.count) == 1, "Fast enough")

        // Each pass within the limit, 48 ms together.
        film.cost["a4k"] = 16
        try film.play(5)
        #expect(film.running.isEmpty)
        let reason = "a4k took at least 48.0 ms of GPU time per frame over its 3 passes, over the 41.7 ms a frame shows; "
            + "runs again after 30 s of playback"
        #expect(film.reasons == [reason, reason, reason])

        film.cost["a4k"] = 2
        try film.play(20)
        #expect(film.running.isEmpty, "Not yet due")
        try film.play(10)
        #expect(film.running == ["a4k", "a4k", "a4k"])
        #expect(film.reasons == [nil, nil, nil])
        try film.play(3600)
        #expect(film.changes.count == 3)
        #expect(film.runtime.plans.withLock(\.count) == 3, "No pipeline but for the changes")
    }

    @Test("A node always too slow is tried at most 18 times over two hours, under 0.35% of its frames", arguments: [60, 80, 250])
    func alwaysSlow(cost: Double) async throws {
        let film = try Film(Self.instance(0, "a4k", passes: 2))
        film.cost["a4k"] = cost / 2
        for _ in 0..<12 {
            try film.play(600)
            // The other suites' tests wait on the main actor.
            await Task.yield()
        }
        let started = film.changes.filter { !$0.nodes.isEmpty }.map(\.time)
        let stopped = film.changes.filter(\.nodes.isEmpty).map(\.time)
        #expect((18...19).contains(started.count), "The first run, then retries: \(started)")
        let delays = zip(started.dropFirst(), stopped).map { $0 - $1 }
        #expect(delays.prefix(6) == [30, 60, 120, 240, 480, 480], "\(delays)")
        #expect(delays.dropFirst(4).allSatisfy { $0 == 480 })
        let runs = zip(stopped, started).map { $0 - $1 }
        #expect(runs.dropFirst().allSatisfy { $0 <= 2.25 }, "Given up within: \(runs)")
        #expect(Double(film.slowFrames) < 0.0035 * 24 * 7200, "\(film.slowFrames)")
    }

    /// E.g. at 2160p60, where running the node is what heats the GPU.
    @Test("A node that runs well for a minute waits longer each time; one that ran well for eight starts over")
    func delayStartsOverOnceItRanWell() throws {
        let film = try Film(Self.instance(0, "a4k"))
        func run(_ seconds: Double) throws -> Double {
            film.cost["a4k"] = 5
            try film.play(seconds)
            film.cost["a4k"] = 60
            while film.running == ["a4k"] {
                try film.play(Film.pollInterval)
            }
            let stopped = film.time
            film.cost["a4k"] = 5
            while film.running.isEmpty {
                try film.play(Film.pollInterval)
            }
            return film.time - stopped
        }
        #expect(try run(60) == 30)
        #expect(try run(60) == 60)
        #expect(try run(60) == 120)
        #expect(try run(480) == 30)
    }

    @Test("A slow first frame of a later pipeline, e.g. at another window size, does not bypass a node that runs again", arguments: [2, 60])
    func laterPipelinesAreNotOnTrial(after seconds: Double) throws {
        let film = try Film(Self.instance(0, "a4k"))
        film.cost["a4k"] = 60
        try film.play(5)
        film.cost["a4k"] = 5
        while film.running.isEmpty {
            try film.play(Film.pollInterval)
        }
        try film.play(seconds)
        film.firstFrameCost = 90
        film.target.size = PixelSize(width: 640, height: 360)
        try film.compile()
        #expect(film.runtime.plans.withLock(\.count) == 4, "A new pipeline")
        try film.play(60)
        #expect(film.changes.map(\.nodes) == [["a4k"], [], ["a4k"]])
    }

    @Test("A node whose pipeline cannot be made when it runs again says why")
    func failedRetrySaysWhy() throws {
        let film = try Film(Self.instance(0, "a4k"))
        film.cost["a4k"] = 60
        try film.play(5)
        film.cost["a4k"] = 5
        film.runtime.rejectsNodes.store(true, ordering: .relaxed)
        try film.play(60)
        #expect(film.running.isEmpty)
        let status = try #require(film.compiler.nodeStatuses.first)
        #expect(status.skippedReason?.hasPrefix("pipeline failed: ") == true, "\(status)")
        #expect(status.bypassReason == nil)

        film.runtime.rejectsNodes.store(false, ordering: .relaxed)
        try film.compile()
        #expect(film.running == ["a4k"])
        #expect(film.compiler.nodeStatuses.first?.skippedReason == nil)
    }

    @Test("Other arguments run a bypassed node at once and start its delay over; a value only another node reads does not")
    func changesRunItAtOnce() throws {
        let strength = "test.strength"
        let module = DisplayNodes.Node(MockShaderNode("module", at: .scaled, properties: [strength]))
        let shader = Self.instance(0, "a4k")
        let film = try Film([module] + shader)
        film.compiler.options.nodeProperties = [strength: .double(0.5)]
        try film.compile()
        film.cost = ["a4k": 60]
        try film.play(40)
        #expect(film.running == ["module"])
        #expect(film.reasons.first??.hasSuffix("runs again after 60 s of playback") == true, "Failed once")

        film.compiler.options.nodeProperties = [strength: .double(0.7)]
        try film.compile()
        #expect(film.running == ["module"])
        var changed = shader[0]
        changed.instance?.arguments = ["strength": .double(0.2)]
        #expect(film.compiler.setNodes([module, changed]) == .arguments)
        try film.compile()
        #expect(film.running == ["a4k", "module"])
        try film.play(2)
        #expect(film.reasons.contains { $0?.hasSuffix("runs again after 30 s of playback") == true }, "\(film.reasons)")
    }

    @Test("Nodes bypassed together run again one after another, each by its own delay")
    func nodesDoNotFailEachOther() throws {
        let film = try Film(Self.instance(0, "slow") + Self.instance(1, "fast"))
        film.cost = ["slow": 60, "fast": 60]
        try film.play(5)
        #expect(film.running.isEmpty)
        film.cost["fast"] = 5
        try film.play(35)
        let first = film.changes.dropFirst(2)
        #expect(first.map(\.nodes) == [["slow"], [], ["fast"]], "One at a time")
        try film.play(7200)
        #expect(film.running == ["fast"])
        #expect(film.reasons[1] == nil)
        #expect(film.changes.count < 45)
        #expect(film.changes.dropFirst(5).allSatisfy { $0.nodes.contains("fast") }, "Never bypassed with the slow one")
    }

    @Test("Turned off by the user, a bypassed node neither runs again nor keeps another from it")
    func turnedOffNodeWaits() throws {
        let shaders = Self.instance(0, "off") + Self.instance(1, "on")
        let film = try Film(shaders)
        film.cost = ["off": 60, "on": 60]
        try film.play(5)
        var off = shaders[0]
        off.instance?.isBypassed = true
        #expect(film.compiler.setNodes([off, shaders[1]]) == .instances)
        try film.compile()
        film.cost = [:]
        try film.play(60)
        #expect(film.running == ["on"])
        #expect(film.compiler.setNodes(shaders) == .instances)
        try film.compile()
        #expect(film.running == ["on"], "Still due later")
        try film.play(30)
        #expect(film.running == ["off", "on"])
    }

    /// Advances `clock` until `condition` holds or `seconds` passed, no faster than frames are drawn and the monitor polls:
    /// time in which no frame was drawn does not count for a retry, and a poll counts as `positionInterval` however late.
    private func play(_ harness: Harness, _ clock: ManualHostClock, seconds: Double, until condition: () -> Bool) async -> Bool {
        // Half of `positionInterval`, so every poll is on time and follows a frame.
        let step = 0.5
        for _ in 0..<Int(seconds / step) {
            if condition() { return true }
            let renders = harness.renders
            clock.advance(milliseconds: step * 1000)
            guard await harness.wait({ harness.renders > renders && clock.sleeperCount > 0 || condition() }) else { return false }
        }
        return condition()
    }

    @Test("Only time playing counts, across pauses and seeks; nothing polls while paused")
    func pausedTimeDoesNotCount() async throws {
        let clock = ManualHostClock()
        // No audio: a step outruns its decoding on a slow machine, and the clock then waits for audio, not for frames.
        let harness = Harness(
            media: MockMedia(duration: 600, hasAudio: false), nodeTypes: [MockDisplayNodeType("slow", at: [.main])], hostClock: clock
        ) { $0.positionInterval = 1 }
        try DisplayNodeInstanceTests.set(harness, [DisplayNodeInstanceTests.entry("slow")])
        try await harness.start()
        let running = { DisplayNodeInstanceTests.nodeIDs(harness) == ["slow"] }
        #expect(await harness.advance { running() && harness.session.state == .playing && harness.renders > 0 })
        let plan = try #require(harness.session.displayPlan)
        harness.runtime.passTimes.withLock { times in
            times = plan.passes.map { _ in DisplayPassTime(frames: 8, time: 8 * 60_000_000, recentMinimum: 60_000_000) }
        }
        #expect(await harness.advance { !running() })
        harness.runtime.passTimes.withLock { $0 = [] }
        let bypassed = clock.now().nanoseconds

        let played = { Double(clock.now().nanoseconds - bypassed) / 1e9 }
        #expect(await play(harness, clock, seconds: 20) { played() >= 10 })
        try await harness.player.execute(.pause)
        #expect(await harness.wait { clock.sleeperCount == 0 || harness.session.state == .paused })
        clock.advance(milliseconds: 3_600_000)
        try await Task.sleep(for: .milliseconds(50))
        #expect(!running(), "An hour paused")
        #expect(clock.sleeperCount == 0, "Nothing polls")

        try await harness.player.execute(.play)
        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 300), mode: .exact))
        #expect(await harness.advance { harness.session.state == .playing })
        let resumed = clock.now().nanoseconds
        #expect(await play(harness, clock, seconds: 40) { running() }, harness.waitContext)
        #expect(Double(clock.now().nanoseconds - resumed) / 1e9 >= 19, "The 30 s less the 10 before the pause")
        #expect(DisplayNodeInstanceTests.displayStatuses(harness).map(\.bypassReason) == [nil])
        await harness.session.shutdown()
    }

    @Test("Without a frame drawn, as with the window hidden or playback waiting for data, a bypassed node waits")
    func hiddenTimeDoesNotCount() async throws {
        let harness = Harness(media: DisplayNodeTests.outlastingMedia, nodeTypes: [MockDisplayNodeType("slow", at: [.main])])
        try DisplayNodeInstanceTests.set(harness, [DisplayNodeInstanceTests.entry("slow")])
        try await harness.start()
        let running = { DisplayNodeInstanceTests.nodeIDs(harness) == ["slow"] }
        #expect(await harness.wait { harness.renders > 3 && running() })
        let plan = try #require(harness.session.displayPlan)
        harness.runtime.passTimes.withLock { times in
            times = plan.passes.map { _ in DisplayPassTime(frames: 8, time: 8 * 60_000_000, recentMinimum: 60_000_000) }
        }
        #expect(await harness.wait { !running() })
        harness.runtime.passTimes.withLock { $0 = [] }
        // Paused, nothing is drawn and the monitor does not poll: the test does.
        try await harness.player.execute(.pause)
        let presenter = try #require(harness.presenters.last)
        #expect(await harness.wait { !presenter.active.load(ordering: .acquiring) })
        let binding = try #require(harness.session.binding)
        // Takes the last frame, unless the monitor did.
        binding.judgeSlowNodes(after: 0)
        for _ in 0..<10 { binding.judgeSlowNodes(after: 14) }
        #expect(!running(), "No poll follows a frame")

        // As judged: counted only once `runtime` rendered it.
        let drawn = { harness.player.statistics.playback.framesRendered }
        for step in 1...3 {
            #expect(!running(), "\(step)")
            let before = drawn()
            try await harness.player.execute(.frameStep, .forward)
            #expect(await harness.wait { drawn() > before })
            binding.judgeSlowNodes(after: 11)
        }
        #expect(running())
        await harness.session.shutdown()
    }
}
