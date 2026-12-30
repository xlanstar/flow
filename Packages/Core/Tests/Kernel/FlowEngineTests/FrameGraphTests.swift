@_spi(Testing) @testable import FlowEngine
import CoreVideo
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

/// docs/architecture/rendering.md#frame-graph with mock modules, real threads, and real time (`MockMedia`: 30 fps, a
/// keyframe every 10 frames): segments from `MockFrameRuntime` between the decoder and the display.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct FrameGraphTests {
    /// A harness whose `render.frame-nodes` has one entry per runtime, in order, of a type of that runtime.
    static func harness(
        media: MockMedia = MockMedia(duration: 1.5),
        _ runtimes: [MockFrameRuntime],
        videoDecoders: [MockVideoDecoderFactory] = [MockVideoDecoderFactory(id: "mock-hw")],
        configure: (inout EngineConfiguration) -> Void = { _ in }
    ) -> Harness {
        Harness(
            media: media,
            videoDecoders: videoDecoders,
            frameRuntimes: runtimes,
            nodeTypes: runtimes.map { MockNodeType($0.id.rawValue, runtime: $0.id) },
            frameNodes: runtimes.map { ["type": .string($0.id.rawValue)] },
            configure: configure
        )
    }

    static func nanoseconds(_ index: Int64, rate: Int64 = 30) -> Int64 {
        MediaTime(value: index, timescale: Int32(rate)).nanoseconds
    }

    /// PTS of the frames rendered in `generation`, once each, in order.
    static func shown(_ harness: Harness, in generation: UInt32? = nil) -> [Int64] {
        var shown: [Int64] = []
        for entry in harness.runtime.renders.snapshot where generation == nil || entry.generation == generation {
            if shown.last != entry.pts.nanoseconds { shown.append(entry.pts.nanoseconds) }
        }
        return shown
    }

    // MARK: Playback

    /// Every frame passes through the segment to the end; the segment and the decoder get their budgets.
    @Test func playsThroughASegmentToTheEnd() async throws {
        let runtime = MockFrameRuntime(requirements: SegmentRequirements(pixelFormats: [.nv12], heldInputFrames: 2))
        let harness = Self.harness([runtime])
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .ended })
        let budget = VideoFrameBudget(highWater: 5, displayFramesInFlight: 2, segmentInputFrames: [2])
        let makes = runtime.makes.withLock { $0 }
        #expect(makes.count == 1)
        #expect(makes.first?.maxHeldFrames == budget.segmentHeldFrames[0])
        #expect(harness.videoDecoders[0].counters.heldFrames.load(ordering: .relaxed) == budget.decoderHeldFrames)
        let frames = (0..<45).map { Self.nanoseconds($0) }
        #expect(harness.player.statistics.frameSegments.first?.outputFrames == UInt64(frames.count))
        // From the first frame to the last, in order; a Render thread late under load drops some.
        let shown = Self.shown(harness)
        #expect(shown.first == frames.first && shown.last == frames.last && shown == frames.filter(Set(shown).contains), "\(shown)")
        #expect(harness.runtime.renders.generationRegressions.load(ordering: .relaxed) == 0)
        #expect(harness.events.last == .endFile(.endOfFile))
        await harness.session.shutdown()
    }

    /// docs/architecture/rendering.md#frame-graph: paused, the Frame Graph reads half a second of its output ahead into
    /// the `FrameQueue`, within the byte cap and never below the high water (`MockMedia`: 64×36 NV12, 3456 bytes).
    @Test(arguments: [(nil, 15), (8 * 3456, 8), (3456, 5)])
    func readsAheadWithinTheMemoryCap(bytes: Int?, frames: Int) async throws {
        let harness = Self.harness(media: MockMedia(duration: 2), [MockFrameRuntime()]) { configuration in
            if let bytes { configuration.frameGraphPrereadBytes = bytes }
        }
        try await harness.start(paused: true)
        #expect(harness.session.pipeline?.video?.frameGraph.map { $0.prereadFrames } == frames)
        // The frame on screen was taken from the queue, before or after it filled.
        try #require(await harness.wait { harness.player.statistics.prereadFrames >= frames - 1 })
        try await Task.sleep(for: .milliseconds(100))
        #expect((frames - 1...frames).contains(harness.player.statistics.prereadFrames), "\(harness.player.statistics.prereadFrames)")
        #expect(harness.session.state == .ready)
        await harness.session.shutdown()
    }

    /// docs/architecture/rendering.md#frame-graph: without entries, or with none that compile, nothing is made.
    @Test(arguments: [[], [["type": PropertyValue.string("unregistered")] as PropertyObject]])
    func noSegmentsMakesNoFrameGraph(entries: [PropertyObject]) async throws {
        let harness = Harness(media: MockMedia(duration: 0.5), frameNodes: entries)
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .playing || harness.session.state == .ended })
        #expect(harness.session.pipeline?.video?.frameGraph == nil)
        #expect(harness.player.statistics.frameSegments.isEmpty)
        #expect(harness.player.statistics.nodes.map(\.skippedReason) == entries.map { _ in "no node type unregistered" })
        await harness.session.shutdown()
    }

    /// The landing is after the last segment, by output PTS: an exact seek shows the output at the target, a keyframe
    /// seek the first output; the segment is reset for each.
    @Test func seeksLandOnTheLastSegmentsOutput() async throws {
        let runtime = MockFrameRuntime(segment: .init(retiming: .frameRate(FrameRate(60))))
        let harness = Self.harness(media: MockMedia(duration: 2), [runtime])
        try await harness.start(paused: true)
        try #require(await harness.wait { harness.restarts == 1 })

        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 0.5), mode: .exact))
        try #require(await harness.wait { harness.restarts == 2 && harness.renders > 1 })
        #expect(harness.runtime.renders.firstPTSByGeneration.withLock { $0[2] } == 500_000_000)

        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 1.2), mode: .keyframe))
        try #require(await harness.wait { harness.restarts == 3 })
        #expect(await harness.wait { harness.runtime.renders.firstPTSByGeneration.withLock { $0[3] } == Self.nanoseconds(30) })
        let segment = try #require(runtime.makes.withLock { $0.first?.segment })
        #expect(segment.resets.load(ordering: .relaxed) >= 3)
        #expect(segment.overlaps.load(ordering: .relaxed) == 0, "Reset only between pulls")
        await harness.session.shutdown()
    }

    /// docs/architecture/rendering.md#frame-graph: only the last segment learns where a seek lands, as the others' outputs
    /// are read by the next segment; a keyframe seek shows every frame.
    @Test func onlyTheLastSegmentGetsTheLanding() async throws {
        let first = MockFrameRuntime(id: "first")
        let last = MockFrameRuntime(id: "last")
        let harness = Self.harness(media: MockMedia(duration: 2), [first, last])
        try await harness.start(paused: true)
        try #require(await harness.wait { harness.restarts == 1 })
        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 0.5), mode: .exact))
        try #require(await harness.wait { harness.restarts == 2 && harness.renders > 1 })
        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 1.2), mode: .keyframe))
        try #require(await harness.wait { harness.restarts == 3 })
        await harness.session.shutdown()

        let landings = try [first, last].map { runtime in
            try #require(runtime.makes.withLock { $0.first?.segment }).landings.withLock { $0 }
        }
        #expect(landings.last == [nil, 500_000_000, nil])
        #expect(landings.first == [nil, nil, nil])
    }

    /// docs/architecture/engine.md#frame-stepping: forward steps take the segment's queued outputs; a back step lands on the output
    /// before the one on screen, not on a decoded frame.
    @Test func framesStepOverTheLastSegmentsOutputs() async throws {
        let runtime = MockFrameRuntime(segment: .init(retiming: .frameRate(FrameRate(60))))
        let harness = Self.harness(media: MockMedia(duration: 2), [runtime])
        try await harness.start(paused: true)
        try #require(await harness.wait { harness.restarts == 1 && harness.renders > 0 })
        for index in Int64(1)...3 {
            try await harness.player.execute(.frameStep, .forward)
            #expect(await harness.wait { harness.runtime.renders.lastPTS.load(ordering: .relaxed) == Self.nanoseconds(index, rate: 60) })
        }
        try await harness.player.execute(.frameStep, .backward)
        #expect(await harness.wait { harness.restarts == 2 })
        #expect(await harness.wait { harness.runtime.renders.lastPTS.load(ordering: .relaxed) == Self.nanoseconds(2, rate: 60) })
        #expect(harness.runtime.renders.lastGeneration.load(ordering: .relaxed) == 2)
        await harness.session.shutdown()
    }

    /// docs/architecture/engine.md#clock-and-av-sync: the display syncs to the last segment's frame rate, and retimed
    /// outputs keep pace with audio to the end, up and down.
    @Test(arguments: [(24, 60), (60, 24)])
    func retimingSegmentsSetTheOutputRate(rates: (Int32, Int32)) async throws {
        let harness = Self.harness([
            MockFrameRuntime(id: "first", segment: .init(retiming: .frameRate(FrameRate(rates.0)))),
            MockFrameRuntime(id: "second", segment: .init(retiming: .frameRate(FrameRate(rates.1)))),
        ])
        try await harness.start()
        #expect(harness.session.pipeline?.video?.source.frameRate == FrameRate(rates.1))
        #expect(await harness.wait { harness.session.state == .ended })
        let rate = Int64(rates.1)
        let shown = Self.shown(harness)
        #expect(shown.first == 0)
        let onGrid = shown.allSatisfy { pts in abs(Self.nanoseconds((pts * rate + 500_000_000) / 1_000_000_000, rate: rate) - pts) <= 1 }
        #expect(onGrid, "On the output grid")
        #expect(try #require(shown.last) >= Self.nanoseconds(Int64(1.5 * Double(rate)) - 2, rate: rate))
        #expect(harness.session.pipeline?.video?.frameGraph?.plan.skipped == [], "Within the time checks")
        let range = harness.presenters.last?.frameRateRange.withLock { $0 }
        #expect(range?.preferred == Double(rates.1))
        #expect(harness.player.statistics.frameSegments.map(\.frameRate) == [FrameRate(rates.0), FrameRate(rates.1)])
        await harness.session.shutdown()
    }

    /// docs/architecture/engine.md#decoding: a decoder fallback mid-play writes into the same root; the segments start
    /// over in its generation.
    @Test func decoderFallbackKeepsTheSegment() async throws {
        let runtime = MockFrameRuntime()
        let fallback = MockVideoDecoderFactory(id: "sw", support: .software)
        let harness = Self.harness([runtime], videoDecoders: [
            MockVideoDecoderFactory(id: "hw", support: .hardware, failsAfterPackets: 8),
            fallback,
        ])
        try await harness.start()
        #expect(await harness.wait { harness.session.activeComponents.videoDecoder == "sw" })
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(runtime.makes.withLock { $0.count } == 1, "Same output, same chain")
        #expect(harness.runtime.renders.generationRegressions.load(ordering: .relaxed) == 0)
        #expect(harness.runtime.renders.lastPTS.load(ordering: .relaxed) == Self.nanoseconds(44))
        await harness.session.shutdown()
    }

    /// A fallback decoder with another output: the chain is built again for it, and the display follows.
    @Test func decoderFallbackWithAnotherOutputRebuildsTheChain() async throws {
        let runtime = MockFrameRuntime()
        let harness = Self.harness([runtime], videoDecoders: [
            MockVideoDecoderFactory(id: "hw", support: .hardware, failsAfterPackets: 8),
            MockVideoDecoderFactory(id: "sw", support: .software, outputFormat: .p010),
        ])
        try await harness.start()
        #expect(await harness.wait { harness.session.displayPlan?.source.pixelFormat == .p010 })
        #expect(await harness.wait { runtime.makes.withLock { $0.count } == 2 })
        #expect(await harness.wait {
            harness.runtime.renders.snapshot.last?.pixelFormat == VideoPixelFormat.p010.cvPixelFormat(range: .limited)
        })
        await harness.session.shutdown()
    }

    /// The chain built for the first decoder's layout gets none of the fallback's frames; the rebuilt chain gets them
    /// from the generation the fallback continues, without decoding again.
    @Test func oldChainNeverGetsTheFallbacksLayout() async throws {
        let inputs = Mutex<[(generation: UInt32, pixelFormat: OSType)]>([])
        let runtime = MockFrameRuntime(segment: .init(retiming: .custom { frame in
            inputs.withLock { $0.append((frame.generation, CVPixelBufferGetPixelFormatType(frame.pixelBuffer))) }
            return [frame]
        }))
        let harness = Self.harness([runtime], videoDecoders: [
            MockVideoDecoderFactory(id: "hw", support: .hardware, failsAfterPackets: 8),
            MockVideoDecoderFactory(id: "sw", support: .software, outputFormat: .p010),
        ])
        try await harness.start()
        #expect(await harness.wait { runtime.makes.withLock { $0.count } == 2 && harness.session.state == .ended })
        let p010 = VideoPixelFormat.p010.cvPixelFormat(range: .limited)
        let seen = inputs.withLock { $0 }
        let firstChain = seen.filter { $0.generation == 1 }
        #expect(!firstChain.isEmpty && firstChain.allSatisfy { $0.pixelFormat != p010 })
        #expect(seen.contains { $0.generation == 2 && $0.pixelFormat == p010 }, "The rebuilt chain plays on")
        #expect(harness.session.pipeline?.generation == 2, "Not decoded again")
        await harness.session.shutdown()
    }

    // MARK: Bypass

    /// docs/architecture/rendering.md#frame-graph: a segment that throws, runs out of time, or breaks the time checks
    /// is left out; the rest is built again and playback goes on from the position in a new generation.
    @Test(arguments: BypassCase.allCases)
    func failingSegmentIsBypassed(_ failure: BypassCase) async throws {
        let gate = MockFrameGate()
        let failing = MockFrameRuntime(id: "failing", segment: failure.segment(gate))
        let kept = MockFrameRuntime(id: "kept")
        let harness = Self.harness(media: MockMedia(duration: 2), [failing, kept]) { configuration in
            configuration.frameGraphFirstFrameTimeout = 0.3
            configuration.frameGraphFrameTimeout = 0.2
        }
        if failure != .firstFrameTimeout { gate.release(10) }
        try await harness.start()
        #expect(await harness.wait { harness.session.pipeline?.video?.frameGraph?.plan.segments.count == 1 })
        let skipped = try #require(harness.session.pipeline?.video?.frameGraph?.plan.skipped.first)
        #expect(skipped.entry == 0)
        #expect(skipped.reason.contains(failure.reason), "\(skipped.reason)")
        #expect(kept.makes.withLock { $0.count } == 2, "Built again")
        #expect(await harness.wait { harness.session.state == .ended })
        let statistics = harness.player.statistics
        #expect(statistics.frameSegments.map(\.runtime) == ["failing", "kept"])
        #expect(statistics.frameSegments.first?.bypassReason?.contains(failure.reason) == true)
        #expect(statistics.frameSegments.last?.bypassReason == nil)
        // Across the rebuild: the first chain's frames too. Not every frame: the restart is from the position, which a
        // busy main actor handles late.
        let outputs = kept.makes.withLock { $0.compactMap(\.segment) }.reduce(0) { $0 + $1.outputs.load(ordering: .relaxed) }
        #expect(statistics.frameSegments.last?.outputFrames == UInt64(outputs), "Counted across the rebuild")
        #expect(statistics.frameSegments.map(\.frameRate) == [FrameRate(30), FrameRate(30)])
        #expect(statistics.nodes.map(\.segment) == [0, 1], "A bypassed node in its segment's row")
        #expect(statistics.nodes.first?.skippedReason?.contains(failure.reason) == true)
        #expect(harness.runtime.renders.generationRegressions.load(ordering: .relaxed) == 0)
        #expect(harness.runtime.renders.lastPTS.load(ordering: .relaxed) == Self.nanoseconds(59))
        let segments = (failing.makes.withLock { $0 } + kept.makes.withLock { $0 }).compactMap(\.segment)
        #expect(segments.allSatisfy { $0.overlaps.load(ordering: .relaxed) == 0 }, "One pull at a time, through the bypass")
        gate.open()
        await harness.session.shutdown()
    }

    /// docs/architecture/rendering.md#frame-graph: a segment `makeSegment` cannot build, such as a script that does not
    /// evaluate, is left out with why, and the video plays through the rest to the end.
    @Test func segmentThatFailsToBuildIsLeftOut() async throws {
        let failing = MockFrameRuntime(id: "failing", failsToMake: true)
        let kept = MockFrameRuntime(id: "kept")
        let harness = Self.harness([failing, kept])
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .ended })
        let statistics = harness.player.statistics
        #expect(statistics.frameSegments.map(\.runtime) == ["kept"])
        #expect(statistics.nodes.map(\.segment) == [nil, 0])
        #expect(statistics.nodes.first?.skippedReason == "failing cannot make a segment")
        let frames = (0..<45).map { Self.nanoseconds($0) }
        #expect(statistics.frameSegments.first?.outputFrames == UInt64(frames.count))
        // From the first frame to the last, in order; a Render thread late under load drops some.
        let shown = Self.shown(harness)
        #expect(shown.first == frames.first && shown.last == frames.last && shown == frames.filter(Set(shown).contains), "\(shown)")
        await harness.session.shutdown()
    }

    /// docs/architecture/rendering.md#frame-graph: a `makeSegment` past `frameGraphFirstFrameTimeout` at load, such as
    /// a script that hangs, is left out at the limit and the load goes on, its first frame through the rest; the
    /// abandoned build makes nothing more once the call returns.
    @Test func hungBuildAtLoadIsLeftOutAtTheLimit() async throws {
        let makeGate = MockGate()
        let hung = MockFrameRuntime(id: "hung", makeGate: makeGate)
        let kept = MockFrameRuntime(id: "kept")
        let harness = Self.harness([hung, kept]) { $0.frameGraphFirstFrameTimeout = 0.3 }
        let clock = ContinuousClock()
        let start = clock.now
        try await harness.start()
        let loading = clock.now - start
        #expect(loading >= .milliseconds(300), "\(loading)")
        // At the configured limit, not the default: timed off the main actor, which a busy one would stretch.
        let hungStart = try #require(hung.makeStarts.withLock { $0.first })
        let keptStart = try #require(kept.makeStarts.withLock { $0.first })
        let waited = keptStart - hungStart
        #expect(waited >= .milliseconds(300) && waited < .seconds(EngineConfiguration().frameGraphFirstFrameTimeout), "\(waited)")
        #expect(await harness.wait { harness.session.state == .ended })
        let statistics = harness.player.statistics
        #expect(statistics.frameSegments.map(\.runtime) == ["kept"])
        #expect(statistics.nodes.first?.skippedReason == "not built within 0.3 seconds")
        let frames = (0..<45).map { Self.nanoseconds($0) }
        #expect(statistics.frameSegments.first?.outputFrames == UInt64(frames.count))
        // From the first frame to the last, in order; a Render thread late under load drops some.
        let shown = Self.shown(harness)
        #expect(shown.first == frames.first && shown.last == frames.last && shown == frames.filter(Set(shown).contains), "\(shown)")
        makeGate.open()
        #expect(await harness.wait { hung.makes.withLock { $0.count } == 1 })
        try await Task.sleep(for: .milliseconds(50))
        #expect(kept.makes.withLock { $0.count } == 1, "The abandoned build stopped")
        await harness.session.shutdown()
    }

    /// The chain built again after a bypass leaves a `makeSegment` past the limit out too, and plays on without it.
    @Test func hungBuildAfterABypassIsLeftOutAtTheLimit() async throws {
        let makeGate = MockGate()
        let failing = MockFrameRuntime(id: "failing", segment: .init(failsAtFrame: 8))
        let hung = MockFrameRuntime(id: "hung", makeGate: makeGate, ungatedMakes: 1)
        let harness = Self.harness(media: MockMedia(duration: 2), [failing, hung]) { $0.frameGraphFirstFrameTimeout = 0.3 }
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .ended })
        let statistics = harness.player.statistics
        #expect(statistics.frameSegments.map(\.runtime) == ["failing"])
        #expect(statistics.frameSegments.first?.bypassReason?.contains("segment failed at frame 8") == true)
        #expect(statistics.nodes.last?.skippedReason == "not built within 0.3 seconds")
        #expect(harness.runtime.renders.lastPTS.load(ordering: .relaxed) == Self.nanoseconds(59))
        makeGate.open()
        await harness.session.shutdown()
    }

    enum BypassCase: CaseIterable {
        case throwsError
        case firstFrameTimeout
        case frameTimeout
        case timeViolation

        func segment(_ gate: MockFrameGate) -> MockFrameSegment.Configuration {
            switch self {
            case .throwsError: MockFrameSegment.Configuration(failsAtFrame: 12)
            case .firstFrameTimeout, .frameTimeout: MockFrameSegment.Configuration(delay: .gate(gate))
            case .timeViolation:
                MockFrameSegment.Configuration(retiming: .custom { frame in
                    let doubled = VideoFrame(
                        pixelBuffer: frame.pixelBuffer, pts: frame.pts * 2, duration: frame.duration, color: frame.color,
                        geometry: frame.geometry, generation: frame.generation
                    )
                    return [doubled]
                })
            }
        }

        var reason: String {
            switch self {
            case .throwsError: "segment failed at frame 12"
            case .firstFrameTimeout: "no frame within 0.3"
            case .frameTimeout: "no frame within 0.2"
            case .timeViolation: "ahead of input"
            }
        }
    }

    /// docs/architecture/engine.md#decoding: a decoder reset decodes again from the keyframe; the segment starts over in
    /// the new generation and plays to the end.
    @Test func decoderResetKeepsTheSegment() async throws {
        let runtime = MockFrameRuntime()
        let harness = Self.harness([runtime], videoDecoders: [MockVideoDecoderFactory(id: "hw", resetsAtPackets: [12])])
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(runtime.makes.withLock { $0.count } == 1)
        #expect(harness.session.pipeline?.video?.frameGraph?.plan.skipped == [])
        #expect(harness.runtime.renders.lastPTS.load(ordering: .relaxed) == Self.nanoseconds(44))
        await harness.session.shutdown()
    }

    // MARK: Statistics

    /// docs/architecture/rendering.md#frame-graph: each segment's frames out and own time in `next()`, and the entries'
    /// nodes and where they run.
    @Test func statisticsListTheSegmentsAndNodes() async throws {
        let slow = MockFrameRuntime(id: "slow", segment: .init(delay: .sleep(.milliseconds(2))))
        let fast = MockFrameRuntime(id: "fast")
        let harness = Self.harness(media: MockMedia(duration: 1.5), types: [slow, fast], entries: [
            Self.entry("slow"), ["type": .string("fast"), "bypass": .bool(true)], Self.entry("missing"), Self.entry("fast"),
        ])
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .ended })
        let statistics = harness.player.statistics
        #expect(statistics.frameSegments.map(\.runtime) == ["slow", "fast"])
        #expect(statistics.frameSegments.map(\.nodes) == [["slow"], ["fast"]])
        #expect(statistics.frameSegments.map(\.outputFrames) == [45, 45])
        let times = statistics.frameSegments.map(\.time)
        #expect(times.first.map { $0 >= 45 * 2_000_000 } == true, "\(times)")
        #expect(times.last.map { $0 < times[0] / 2 } == true, "Its input's time excluded: \(times)")
        #expect(statistics.nodes == [
            PlayerStatistics.NodeStatus(id: "slow", position: .frame(entry: 0), type: "slow", segment: 0),
            PlayerStatistics.NodeStatus(id: "fast", position: .frame(entry: 1), type: "fast", skippedReason: "bypassed"),
            PlayerStatistics.NodeStatus(id: "missing", position: .frame(entry: 2), type: "missing", skippedReason: "no node type missing"),
            PlayerStatistics.NodeStatus(id: "fast", position: .frame(entry: 3), type: "fast", segment: 1),
        ])
        await harness.session.shutdown()
        #expect(harness.player.statistics.frameSegments.isEmpty && harness.player.statistics.nodes.isEmpty)
    }

    // MARK: Changes while playing

    /// A harness of one node type per runtime, named after it, whose `render.frame-nodes` starts as `entries`.
    static func harness(
        media: MockMedia = MockMedia(duration: 3),
        types runtimes: [MockFrameRuntime],
        entries: [PropertyObject],
        videoDecoders: [MockVideoDecoderFactory] = [MockVideoDecoderFactory(id: "mock-hw")],
        configure: (inout EngineConfiguration) -> Void = { _ in }
    ) -> Harness {
        Harness(
            media: media,
            videoDecoders: videoDecoders,
            frameRuntimes: runtimes,
            nodeTypes: runtimes.map { MockNodeType($0.id.rawValue, runtime: $0.id) },
            frameNodes: entries,
            configure: configure
        )
    }

    static func entry(_ type: String) -> PropertyObject { ["type": .string(type)] }

    /// Returns once the loaded pipeline ran the commands queued so far, such as a `render.frame-nodes` change.
    static func settle(_ harness: Harness) async throws {
        let pipeline = try #require(harness.session.pipeline)
        await withCheckedContinuation { continuation in pipeline.commands.enqueue { continuation.resume() } }
    }

    /// docs/architecture/rendering.md#frame-graph: adding the first node while playing makes a decoder writing into a
    /// root queue, removing the last one writing into the `FrameQueue`; each goes on from the position in a new
    /// generation.
    @Test func addingTheFirstAndRemovingTheLastNodeWhilePlaying() async throws {
        let runtime = MockFrameRuntime()
        let harness = Self.harness(types: [runtime], entries: [])
        let decoder = harness.videoDecoders[0].counters
        try await harness.start()
        try #require(await harness.wait { harness.restarts == 1 && harness.position > 0.3 })
        #expect(harness.session.pipeline?.video?.frameGraph == nil)

        try harness.player.set(.renderFrameNodes, to: [Self.entry("mock-frame")])
        #expect(await harness.wait { harness.session.pipeline?.video?.frameGraph != nil })
        #expect(runtime.makes.withLock { $0.count } == 1)
        #expect(decoder.makes.load(ordering: .relaxed) == 2, "A decoder writing into the root queue")
        #expect(await harness.wait { harness.runtime.renders.firstPTSByGeneration.withLock { $0[2] ?? 0 } > 0 }, "From the position")

        try #require(await harness.wait { harness.position > 1.5 })
        try harness.player.set(.renderFrameNodes, to: [])
        #expect(await harness.wait { harness.session.pipeline?.video?.frameGraph == nil })
        #expect(decoder.makes.load(ordering: .relaxed) == 3)
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(decoder.live.load(ordering: .relaxed) == 1)
        #expect(harness.runtime.renders.generationRegressions.load(ordering: .relaxed) == 0)
        #expect(harness.runtime.renders.lastPTS.load(ordering: .relaxed) == Self.nanoseconds(89))
        await harness.session.shutdown()
    }

    /// Entries that compile to the same plan build nothing; another plan that the decoder fits (its first segment takes
    /// the decoder's output, and the decoder holds as many frames as the plan's budget gives it) builds only the chain
    /// again.
    @Test func changingTheNodesKeepsTheDecoder() async throws {
        let first = MockFrameRuntime(id: "first")
        let second = MockFrameRuntime(id: "second")
        let harness = Self.harness(types: [first, second], entries: [Self.entry("first")])
        let decoder = harness.videoDecoders[0].counters
        try await harness.start()
        try #require(await harness.wait { harness.restarts == 1 })
        let stage = try #require(harness.session.pipeline?.video?.frameGraph)

        // Not a parameter of the type, so `make` gets the same arguments.
        try harness.player.set(.renderFrameNodes, to: [["type": .string("first"), "unknown": .int(1)]])
        try await Self.settle(harness)
        #expect(first.makes.withLock { $0.count } == 1)

        try harness.player.set(.renderFrameNodes, to: [Self.entry("second")])
        #expect(await harness.wait { harness.session.pipeline?.video?.frameGraph?.plan.segments.map(\.runtime.id) == [second.id] })
        #expect(second.makes.withLock { $0.count } == 1)
        #expect(first.makes.withLock { $0.count } == 1)
        #expect(harness.session.pipeline?.video?.frameGraph === stage)
        #expect(decoder.makes.load(ordering: .relaxed) == 1)
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(harness.runtime.renders.generationRegressions.load(ordering: .relaxed) == 0)
        #expect(harness.runtime.renders.lastPTS.load(ordering: .relaxed) == Self.nanoseconds(89))
        await harness.session.shutdown()
    }

    /// A node added while playing whose `makeSegment` runs past the limit is left out at it, while the current chain
    /// plays; the chain built without it goes on from the position.
    @Test func hungBuildOfANodeChangeIsLeftOutAtTheLimit() async throws {
        let makeGate = MockGate()
        let first = MockFrameRuntime(id: "first")
        let hung = MockFrameRuntime(id: "hung", makeGate: makeGate)
        let harness = Self.harness(types: [first, hung], entries: [Self.entry("first")]) { $0.frameGraphFirstFrameTimeout = 0.3 }
        try await harness.start()
        try #require(await harness.wait { harness.restarts == 1 && harness.position > 0.3 })

        try harness.player.set(.renderFrameNodes, to: [Self.entry("first"), Self.entry("hung")])
        #expect(await harness.wait { harness.player.statistics.nodes.last?.skippedReason == "not built within 0.3 seconds" })
        #expect(harness.session.pipeline?.video?.frameGraph?.plan.segments.map(\.runtime.id) == [first.id])
        #expect(first.makes.withLock { $0.count } == 3, "At load, in the abandoned build, and without the hung node")
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(harness.runtime.renders.generationRegressions.load(ordering: .relaxed) == 0)
        #expect(harness.runtime.renders.lastPTS.load(ordering: .relaxed) == Self.nanoseconds(89))
        makeGate.open()
        await harness.session.shutdown()
    }

    /// docs/architecture/rendering.md#frame-graph: a node that does not take the decoder's output takes a decoder that
    /// outputs what it does, as at load; the display follows.
    @Test func nodeTheDecoderDoesNotFitTakesAnotherDecoder() async throws {
        let nv12 = MockFrameRuntime(id: "nv12", requirements: SegmentRequirements(pixelFormats: [.nv12], heldInputFrames: 0))
        let p010 = MockFrameRuntime(id: "p010", requirements: SegmentRequirements(pixelFormats: [.p010], heldInputFrames: 0))
        let harness = Self.harness(types: [nv12, p010], entries: [Self.entry("nv12")], videoDecoders: [
            MockVideoDecoderFactory(id: "hw", support: .hardware),
            MockVideoDecoderFactory(id: "sw", support: .software, outputFormat: .p010),
        ])
        try await harness.start()
        try #require(await harness.wait { harness.restarts == 1 })
        #expect(harness.session.activeComponents.videoDecoder == "hw")

        try harness.player.set(.renderFrameNodes, to: [Self.entry("p010")])
        #expect(await harness.wait { harness.session.activeComponents.videoDecoder == "sw" })
        #expect(harness.session.pipeline?.video?.frameGraph?.plan.segments.map(\.runtime.id) == [p010.id])
        #expect(await harness.wait { harness.session.displayPlan?.source.pixelFormat == .p010 })
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(harness.videoDecoders[0].counters.live.load(ordering: .relaxed) == 0)
        #expect(harness.runtime.renders.generationRegressions.load(ordering: .relaxed) == 0)
        await harness.session.shutdown()
    }

    /// A node no decoder can feed, added without a Frame Graph, keeps the decoder playing in the same generation and says
    /// why in the statistics.
    @Test func undecodableNodeKeepsTheDecoder() async throws {
        let p010 = MockFrameRuntime(id: "p010", requirements: SegmentRequirements(pixelFormats: [.p010], heldInputFrames: 0))
        let harness = Self.harness(types: [p010], entries: [])
        let decoder = harness.videoDecoders[0].counters
        try await harness.start()
        try #require(await harness.wait { harness.restarts == 1 })
        let generation = try #require(harness.session.pipeline?.generation)

        try harness.player.set(.renderFrameNodes, to: [Self.entry("p010")])
        try await Self.settle(harness)
        #expect(harness.session.pipeline?.video?.frameGraph == nil)
        #expect(harness.session.pipeline?.generation == generation)
        #expect(decoder.live.load(ordering: .relaxed) == 1, "The decoder made to try is released")
        #expect(harness.session.activeComponents.videoDecoder == "mock-hw")
        let reason = try #require(harness.player.statistics.nodes.first?.skippedReason)
        #expect(reason.hasPrefix("no video decoder for it"), "\(reason)")
        #expect(p010.makes.withLock { $0.count } == 0)
        await harness.session.shutdown()
    }

    /// Paused, a node change shows the new generation's frame at the position and stays paused.
    @Test func nodeChangeWhilePausedShowsTheFrame() async throws {
        let runtime = MockFrameRuntime()
        let harness = Self.harness(types: [runtime], entries: [])
        try await harness.start(paused: true)
        try #require(await harness.wait { harness.session.state == .ready && harness.renders > 0 })
        let shown = harness.runtime.renders.lastGeneration.load(ordering: .relaxed)

        try harness.player.set(.renderFrameNodes, to: [Self.entry("mock-frame")])
        #expect(await harness.wait { harness.runtime.renders.lastGeneration.load(ordering: .relaxed) > shown })
        #expect(harness.session.state == .ready)
        #expect(harness.session.pipeline?.video?.frameGraph != nil)
        await harness.session.shutdown()
    }

    /// PIPE-04: paused, a parameter change shows the frame at the position again, made by the new instance, and stays
    /// paused.
    @Test func parameterChangeWhilePausedShowsTheFrameAgain() async throws {
        let runtime = MockFrameRuntime()
        let strength = NodeParameter(name: "strength", title: "Strength", kind: .number(0...10, isInteger: true), defaultValue: .int(1))
        let harness = Harness(
            frameRuntimes: [runtime],
            nodeTypes: [MockNodeType("mock-frame", runtime: runtime.id, parameters: [strength])],
            frameNodes: [["type": .string("mock-frame"), "strength": .int(1)]]
        )
        try await harness.start(paused: true)
        try #require(await harness.wait { harness.session.state == .ready && harness.renders > 0 })
        let shown = harness.runtime.renders.lastGeneration.load(ordering: .relaxed)
        let position = harness.runtime.renders.lastPTS.load(ordering: .relaxed)

        try harness.player.set(.renderFrameNodes, to: [["type": .string("mock-frame"), "strength": .int(2)]])
        #expect(await harness.wait { harness.runtime.renders.lastGeneration.load(ordering: .relaxed) > shown })
        #expect(runtime.makes.withLock { $0.count } == 2, "The new instance")
        #expect(harness.runtime.renders.lastPTS.load(ordering: .relaxed) == position)
        #expect(harness.session.state == .ready)
        await harness.session.shutdown()
    }

    /// docs/architecture/rendering.md#frame-graph: a change while the load builds the Frame Graph is applied once the
    /// load ends.
    @Test func changeDuringTheLoadAppliesAfterIt() async throws {
        let makeGate = MockGate()
        let first = MockFrameRuntime(id: "first", makeGate: makeGate)
        let second = MockFrameRuntime(id: "second")
        let harness = Self.harness(types: [first, second], entries: [Self.entry("first")])
        let load = Task { try await harness.start() }
        try #require(await harness.wait { makeGate.arrivals.load(ordering: .relaxed) == 1 })
        try harness.player.set(.renderFrameNodes, to: [Self.entry("second")])
        makeGate.open()
        try await load.value
        #expect(await harness.wait { harness.session.pipeline?.video?.frameGraph?.plan.segments.map(\.runtime.id) == [second.id] })
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(harness.runtime.renders.generationRegressions.load(ordering: .relaxed) == 0)
        await harness.session.shutdown()
    }

    // MARK: Format negotiation and budget

    /// docs/architecture/engine.md#frame-budget: a plan whose segments hold more frames takes a decoder made for them only if
    /// the decoder bounds its pool by `heldFrames`; one that grows its own (VideoToolbox) is kept with the stage.
    @Test(arguments: [false, true])
    func largerBudgetReplacesOnlyAFixedPoolDecoder(usesHeldFrames: Bool) async throws {
        let small = MockFrameRuntime(id: "small")
        let large = MockFrameRuntime(id: "large", requirements: SegmentRequirements(pixelFormats: [.nv12], heldInputFrames: 4))
        let harness = Self.harness(types: [small, large], entries: [Self.entry("small")], videoDecoders: [
            MockVideoDecoderFactory(id: "mock-hw", usesHeldFrames: usesHeldFrames),
        ])
        let decoder = harness.videoDecoders[0].counters
        try await harness.start()
        try #require(await harness.wait { harness.restarts == 1 })
        let stage = try #require(harness.session.pipeline?.video?.frameGraph)

        try harness.player.set(.renderFrameNodes, to: [Self.entry("large")])
        #expect(await harness.wait { harness.session.pipeline?.video?.frameGraph?.plan.segments.map(\.runtime.id) == [large.id] })
        let budget = VideoFrameBudget(highWater: 5, displayFramesInFlight: 2, segmentInputFrames: [4])
        #expect(decoder.makes.load(ordering: .relaxed) == (usesHeldFrames ? 2 : 1))
        #expect((harness.session.pipeline?.video?.frameGraph === stage) == !usesHeldFrames)
        if usesHeldFrames { #expect(decoder.heldFrames.load(ordering: .relaxed) == budget.decoderHeldFrames) }
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(harness.runtime.renders.generationRegressions.load(ordering: .relaxed) == 0)
        await harness.session.shutdown()
    }

    /// docs/architecture/rendering.md#frame-graph: a bypass that leaves a first segment not taking the decoder's output
    /// takes a decoder that outputs what it takes, as at load; the statistics go on across it.
    @Test func bypassTakesADecoderForTheNewFirstSegment() async throws {
        let failing = MockFrameRuntime(
            id: "failing", requirements: SegmentRequirements(pixelFormats: [.nv12], heldInputFrames: 0),
            segment: .init(failsAtFrame: 8, outputFormat: .p010)
        )
        let p010 = MockFrameRuntime(id: "p010", requirements: SegmentRequirements(pixelFormats: [.p010], heldInputFrames: 0))
        let harness = Self.harness(media: MockMedia(duration: 2), types: [failing, p010], entries: [Self.entry("failing"), Self.entry("p010")], videoDecoders: [
            MockVideoDecoderFactory(id: "hw", support: .hardware),
            MockVideoDecoderFactory(id: "sw", support: .software, outputFormat: .p010),
        ])
        try await harness.start()
        #expect(harness.session.activeComponents.videoDecoder == "hw")
        #expect(await harness.wait { harness.session.activeComponents.videoDecoder == "sw" })
        #expect(harness.session.pipeline?.video?.frameGraph?.plan.segments.map(\.runtime.id) == [p010.id])
        #expect(await harness.wait { harness.session.state == .ended })
        let statistics = harness.player.statistics
        #expect(statistics.frameSegments.map(\.runtime) == ["failing", "p010"])
        #expect(statistics.frameSegments.first?.bypassReason?.contains("segment failed at frame 8") == true)
        #expect(statistics.frameSegments.last?.bypassReason == nil)
        let outputs = p010.makes.withLock { $0.compactMap(\.segment) }.reduce(0) { $0 + $1.outputs.load(ordering: .relaxed) }
        #expect(statistics.frameSegments.last?.outputFrames == UInt64(outputs), "Counted across the new path")
        #expect(harness.videoDecoders[0].counters.live.load(ordering: .relaxed) == 0)
        #expect(harness.runtime.renders.generationRegressions.load(ordering: .relaxed) == 0)
        #expect(harness.runtime.renders.lastPTS.load(ordering: .relaxed) == Self.nanoseconds(59))
        await harness.session.shutdown()
    }

    /// A first segment left out at load leaves the next one, which does not take the decoder's output, a decoder for it.
    @Test func segmentLeftOutAtLoadTakesADecoderForTheNext() async throws {
        let unbuildable = MockFrameRuntime(
            id: "unbuildable", requirements: SegmentRequirements(pixelFormats: [.nv12], heldInputFrames: 0), failsToMake: true
        )
        let p010 = MockFrameRuntime(id: "p010", requirements: SegmentRequirements(pixelFormats: [.p010], heldInputFrames: 0))
        let harness = Self.harness(types: [unbuildable, p010], entries: [Self.entry("unbuildable"), Self.entry("p010")], videoDecoders: [
            MockVideoDecoderFactory(id: "hw", support: .hardware),
            MockVideoDecoderFactory(id: "sw", support: .software, outputFormat: .p010),
        ])
        try await harness.start()
        #expect(harness.session.activeComponents.videoDecoder == "sw")
        #expect(harness.session.pipeline?.video?.frameGraph?.plan.segments.map(\.runtime.id) == [p010.id])
        #expect(harness.player.statistics.nodes.first?.skippedReason == "unbuildable cannot make a segment")
        #expect(harness.videoDecoders[0].counters.live.load(ordering: .relaxed) == 0, "The decoder made to try is released")
        #expect(await harness.wait { harness.session.state == .ended })
        await harness.session.shutdown()
    }

    /// docs/architecture/modules.md#enabling-and-disabling: paired with another display runtime, the chain is built again for it, its
    /// segments budgeted for its frames in flight; the decoder stays when it holds them.
    @Test func displayRuntimeChangeBuildsTheChainAgain() async throws {
        let runtime = MockFrameRuntime()
        let harness = Harness(
            media: MockMedia(duration: 20),
            videoDecoders: [MockVideoDecoderFactory(id: "mock-hw", usesHeldFrames: false)],
            withDisplay: false,
            frameRuntimes: [runtime],
            nodeTypes: [MockNodeType("mock-frame", runtime: runtime.id)],
            frameNodes: [Self.entry("mock-frame")]
        )
        let first = MockDisplayRuntime(id: "first")
        let second = MockDisplayRuntime(id: "second", maxFramesInFlight: 3)
        let firstOwner = RegistrationOwner(id: "first")
        harness.store.add(firstOwner, at: .last)
        try harness.store.makeRegistrar(owner: firstOwner).register(first)
        let display = RegistrationOwner(id: "display")
        harness.store.add(display, at: .last)
        let registrar = harness.store.makeRegistrar(owner: display)
        try registrar.register(harness.presenters)
        try registrar.register(second)
        try await harness.start()
        try #require(await harness.wait { first.renders.count.load(ordering: .relaxed) > 0 })
        let stage = try #require(harness.session.pipeline?.video?.frameGraph)

        harness.store.removeAll(ownedBy: firstOwner)
        #expect(await harness.wait { harness.session.activeComponents.displayRuntime == "second" })
        #expect(await harness.wait { runtime.makes.withLock { $0.count } == 2 })
        let budget = VideoFrameBudget(highWater: 5, displayFramesInFlight: 3, segmentInputFrames: [0])
        #expect(runtime.makes.withLock { $0.last?.maxHeldFrames } == budget.segmentHeldFrames[0])
        #expect(harness.session.pipeline?.video?.frameGraph === stage)
        #expect(harness.videoDecoders[0].counters.makes.load(ordering: .relaxed) == 1)
        #expect(await harness.wait { second.renders.count.load(ordering: .relaxed) > 0 })
        await harness.session.shutdown()
    }

    /// Paired with a display runtime that does not take the segment's output, the segment is left out and the frames go
    /// to the display from a decoder that outputs what it takes.
    @Test func displayThatDoesNotTakeTheOutputTakesADecoderForIt() async throws {
        let runtime = MockFrameRuntime()
        let harness = Harness(
            media: MockMedia(duration: 20),
            videoDecoders: [
                MockVideoDecoderFactory(id: "nv12"),
                MockVideoDecoderFactory(id: "p010", support: .software, outputFormat: .p010),
            ],
            withDisplay: false,
            frameRuntimes: [runtime],
            nodeTypes: [MockNodeType("mock-frame", runtime: runtime.id)],
            frameNodes: [Self.entry("mock-frame")]
        )
        let first = MockDisplayRuntime(id: "first")
        let second = MockDisplayRuntime(id: "second", acceptedPixelFormats: [.p010])
        let firstOwner = RegistrationOwner(id: "first")
        harness.store.add(firstOwner, at: .last)
        try harness.store.makeRegistrar(owner: firstOwner).register(first)
        let display = RegistrationOwner(id: "display")
        harness.store.add(display, at: .last)
        let registrar = harness.store.makeRegistrar(owner: display)
        try registrar.register(harness.presenters)
        try registrar.register(second)
        try await harness.start()
        try #require(await harness.wait { first.renders.count.load(ordering: .relaxed) > 0 })
        #expect(harness.session.activeComponents.videoDecoder == "nv12")

        harness.store.removeAll(ownedBy: firstOwner)
        #expect(await harness.wait { harness.session.activeComponents.videoDecoder == "p010" })
        #expect(await harness.wait { harness.session.displayPlan?.source.pixelFormat == .p010 })
        let reason = try #require(harness.player.statistics.nodes.first?.skippedReason)
        #expect(reason == "outputs nv12, which the display does not take", "\(reason)")
        #expect(await harness.wait {
            second.renders.snapshot.last?.pixelFormat == VideoPixelFormat.p010.cvPixelFormat(range: .limited)
        })
        await harness.session.shutdown()
    }

    // MARK: Generations

    /// A seek while a pull waits in a segment cancels it without a failure; the new generation starts at the target.
    @Test func seekCancelsABlockedPull() async throws {
        let gate = MockFrameGate()
        let runtime = MockFrameRuntime(segment: .init(delay: .gate(gate)))
        let harness = Self.harness(media: MockMedia(duration: 2), [runtime]) { $0.frameGraphFrameTimeout = 10 }
        gate.release(10)
        try await harness.start()
        try #require(await harness.wait { harness.restarts == 1 && gate.arrivals.load(ordering: .relaxed) == 11 })

        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 1), mode: .exact))
        gate.open()
        #expect(await harness.wait { harness.restarts == 2 })
        #expect(harness.runtime.renders.firstPTSByGeneration.withLock { $0[2] } == 1_000_000_000)
        #expect(runtime.makes.withLock { $0.count } == 1, "Not a failure")
        #expect(harness.session.pipeline?.video?.frameGraph?.plan.skipped == [])
        let segment = try #require(runtime.makes.withLock { $0.first?.segment })
        #expect(segment.overlaps.load(ordering: .relaxed) == 0, "The cancelled pull returned before the reset")
        await harness.session.shutdown()
    }

    /// A seek while the chain is built again after a bypass: once built, it starts at the seek's target.
    @Test func seekDuringRebuildStartsAtTheTarget() async throws {
        let makeGate = MockGate()
        let failing = MockFrameRuntime(id: "failing", segment: .init(failsAtFrame: 8))
        let kept = MockFrameRuntime(id: "kept", makeGate: makeGate, ungatedMakes: 1)
        let harness = Self.harness(media: MockMedia(duration: 2), [failing, kept])
        try await harness.start()
        // The load's restart first: a seek before it supersedes it, and only the seek's is reported.
        try #require(await harness.wait { harness.restarts == 1 && makeGate.arrivals.load(ordering: .relaxed) == 1 })

        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 1.5), mode: .exact))
        makeGate.open()
        #expect(await harness.wait { harness.restarts == 2 })
        let firsts = harness.runtime.renders.firstPTSByGeneration.withLock { $0 }.filter { $0.key > 1 }
        #expect(!firsts.isEmpty && firsts.values.allSatisfy { $0 == 1_500_000_000 }, "\(firsts)")
        #expect(harness.runtime.renders.generationRegressions.load(ordering: .relaxed) == 0)
        await harness.session.shutdown()
    }

    /// docs/architecture/rendering.md#frame-graph: a seek during the rebuild after a bypass is pulled once the control
    /// plane has applied the rebuild, so no frame of it is drawn before the display follows the new output (60 fps to
    /// 30), and the rebuild does not decode the seek's generation again.
    @Test func seekDuringRebuildWaitsForTheRebuildApplied() async throws {
        let makeGate = MockGate()
        let failing = MockFrameRuntime(id: "failing", segment: .init(retiming: .frameRate(FrameRate(60)), failsAtFrame: 8))
        let kept = MockFrameRuntime(id: "kept", makeGate: makeGate, ungatedMakes: 1)
        let harness = Self.harness(media: MockMedia(duration: 2), [failing, kept])
        try await harness.start()
        try #require(await harness.wait { harness.restarts == 1 && makeGate.arrivals.load(ordering: .relaxed) == 1 })
        let pipeline = try #require(harness.session.pipeline)
        // Holds the rebuild's event behind it.
        let (held, release) = AsyncStream<Void>.makeStream()
        pipeline.commands.enqueue { for await _ in held {} }

        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 1.5), mode: .exact))
        makeGate.open()
        // Swapped in with the hold, under one lock.
        try #require(await harness.wait { pipeline.video?.frameGraph?.plan.segments.map(\.runtime.id) == [kept.id] })
        let seekDrawn = harness.runtime.renders.firstPTSByGeneration.withLock { $0.keys.contains { $0 > 1 } }
        #expect(!seekDrawn, "No frame of the seek before the display follows the new output")
        release.finish()
        try #require(await harness.wait { harness.restarts == 2 })
        await withCheckedContinuation { continuation in pipeline.commands.enqueue { continuation.resume() } }

        #expect(pipeline.generation == 2, "Not decoded again")
        let firsts = harness.runtime.renders.firstPTSByGeneration.withLock { $0 }.filter { $0.key > 1 }
        #expect(firsts == [2: 1_500_000_000])
        #expect(harness.presenters.last?.frameRateRange.withLock { $0 }?.preferred == 30)
        #expect(harness.runtime.renders.generationRegressions.load(ordering: .relaxed) == 0)
        await harness.session.shutdown()
    }

    /// Unloading while a pull waits in a segment, or while a rebuild waits in `makeSegment`, stops the stage.
    @Test(arguments: [false, true])
    func shutdownStopsTheStage(duringRebuild: Bool) async throws {
        let gate = MockFrameGate()
        let makeGate = MockGate()
        let failing = MockFrameRuntime(id: "failing", segment: .init(delay: .gate(gate)))
        let kept = MockFrameRuntime(id: "kept", makeGate: makeGate, ungatedMakes: 1)
        let harness = Self.harness([failing, kept]) { $0.frameGraphFrameTimeout = duringRebuild ? 0.1 : 10 }
        gate.release(5)
        try await harness.start()
        if duringRebuild {
            try #require(await harness.wait { makeGate.arrivals.load(ordering: .relaxed) == 1 })
            Task {
                try? await Task.sleep(for: .milliseconds(50))
                makeGate.open()
            }
        } else {
            try #require(await harness.wait { gate.arrivals.load(ordering: .relaxed) == 6 })
        }
        await harness.session.shutdown()
        #expect(harness.session.state == .idle)
        #expect(harness.liveDecoders == 0)
        makeGate.open()
        gate.open()
    }
}

/// docs/architecture/rendering.md#frame-graph: a pull's time counts toward the segment running, not the wait for the
/// root.
struct FrameChainDeadlineTests {
    /// A root that takes `delay` for each frame, like a decoder behind.
    final class SlowRoot: FrameSource {
        let spec = MockRootSource.defaultSpec
        let delay: Duration
        let source: MockRootSource

        init(delay: Duration) throws {
            self.delay = delay
            source = try MockRootSource(count: 10, generation: 1)
        }

        func next() async throws -> VideoFrame? {
            try await Task.sleep(for: delay)
            return try await source.next()
        }

        func reset() {}
    }

    func chain(root: any FrameSource, segment: MockFrameSegment.Configuration) throws -> (tail: SegmentInput, state: FrameChainState) {
        let state = FrameChainState([FrameTimeValidator(heldInputFrames: 0)])
        let input = SegmentInput(0, upstream: root, state: state)
        let made = try MockFrameSegment(input: input, maxHeldFrames: 4, configuration: segment)
        return (SegmentInput(1, upstream: made, input: input, state: state), state)
    }

    /// docs/architecture/engine.md#core-protocols: a segment that keeps the frame rate keeps the root's time grid, one that
    /// retimes leaves it, whatever its own spec says.
    @Test func timeGridFollowsTheFrameRate() throws {
        var spec = MockRootSource.defaultSpec
        spec.timeGrid = FrameRate(60)
        let root = try MockRootSource(spec: spec, count: 4)
        #expect(SegmentInput(0, upstream: root, state: FrameChainState([])).spec.timeGrid == FrameRate(60))
        #expect(try chain(root: root, segment: .init()).tail.spec.timeGrid == FrameRate(60))
        let retimed = try chain(root: root, segment: .init(retiming: .frameRate(FrameRate(48)))).tail.spec
        #expect(retimed.frameRate == FrameRate(48) && retimed.timeGrid == nil)
    }

    @Test func waitingForTheRootDoesNotCount() async throws {
        let (tail, state) = try chain(root: SlowRoot(delay: .milliseconds(60)), segment: .init())
        state.beginPull(limit: .milliseconds(20))
        let pull = Task { try await tail.next() }
        for _ in 0..<25 {
            #expect(state.checkDeadline() != .expired)
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(try await pull.value != nil)
        state.endPull()
        #expect(state.failure == nil)
        #expect(state.checkDeadline() == .idle)
    }

    @Test func blamesTheSegmentRunning() async throws {
        let gate = MockFrameGate()
        let (tail, state) = try chain(root: MockRootSource(count: 10, generation: 1), segment: .init(delay: .gate(gate)))
        state.beginPull(limit: .milliseconds(10))
        let pull = Task { try await tail.next() }
        try await eventually { state.checkDeadline() == .expired }
        #expect(state.failure?.segment == 0)
        #expect(state.failure?.reason.hasPrefix("no frame within") == true)
        pull.cancel()
        _ = try? await pull.value
    }
}
