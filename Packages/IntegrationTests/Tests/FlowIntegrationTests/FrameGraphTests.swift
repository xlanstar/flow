@_spi(Benchmark) @testable import FlowMetal
import FlowController
import FlowEngine
import FlowGraph
import FlowMedia
import FlowModuleAPI
import FlowModuleHost
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import Synchronization
import Testing

/// A Frame Graph module: node type `mock.passthrough` of a runtime whose segments forward their input, and
/// `mock.failing` of one whose segments throw at their 12th frame.
private final class MockFilterModule: FlowModule {
    static let id = "test.mock-filter"
    static let name = "Mock filter"

    init() {}

    func activate(_ context: ModuleContext) throws {
        let passthrough = MockFrameRuntime(id: "mock-frame")
        let failing = MockFrameRuntime(id: "mock-failing", segment: MockFrameSegment.Configuration(failsAtFrame: 12))
        try context.components.register(passthrough)
        try context.components.register(failing)
        try context.components.register(MockNodeType("mock.passthrough", runtime: passthrough.id))
        try context.components.register(MockNodeType("mock.failing", runtime: failing.id))
    }

    func deactivate() {}
}

/// The Metal 4 runtime, and node type `mock.blend`: a `BlendFilterNode` that outputs 60 fps.
private final class BlendModule: FlowModule {
    static let id = "test.blend"
    static let name = "Blend"

    struct BlendType: NodeType {
        let id = "mock.blend"
        let title: LocalizedStringResource = "Blend"
        let runtime = Metal4DisplayRuntime.runtimeID
        let parameters: [NodeParameter] = []

        func make(_ arguments: [String: PropertyValue]) throws -> [any RenderNode] {
            try [BlendFilterNode(frameRate: FrameRate(60))]
        }
    }

    init() {}

    func activate(_ context: ModuleContext) throws {
        try context.components.register(Metal4DisplayRuntime())
        try context.components.register(BlendType())
    }

    func deactivate() {}
}

/// docs/architecture/rendering.md#frame-graph end to end: the real File, FFmpeg, and VideoToolbox modules, a mock Frame
/// Graph module, and `render.frame-nodes` set through the player.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct FrameGraphTests {
    static let passthrough: PropertyObject = ["type": .string("mock.passthrough")]
    static let failing: PropertyObject = ["type": .string("mock.failing")]

    static func harness(_ entries: [PropertyObject]) throws -> Harness {
        let harness = Harness(modules: [ModuleEntry(MockFilterModule.self)])
        try harness.player.set(.renderFrameNodes, to: entries)
        return harness
    }

    /// Frames reach the display zero-copy through the segment; a seek lands on its output, a frame step shows its next
    /// output, and the statistics count its frames.
    @Test func playSeekAndStepThroughASegment() async throws {
        let harness = try Self.harness([Self.passthrough])
        let session = harness.session
        try await harness.load("h264-aac.mp4")
        #expect(session.activeComponents.videoDecoder == "videotoolbox")
        #expect(await harness.wait { session.state == .playing && harness.position > 0.3 })
        #expect(harness.player.statistics.frameSegments.map(\.runtime) == ["mock-frame"])
        let passthrough = PlayerStatistics.NodeStatus(id: "mock.passthrough", position: .frame(entry: 0), type: "mock.passthrough", segment: 0)
        #expect(harness.player.statistics.nodes == [passthrough])

        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 1), mode: .exact))
        let seek = harness.runtime.renders.lastGeneration.load(ordering: .relaxed) + 1
        #expect(await harness.wait { harness.runtime.renders.firstPTSByGeneration.withLock { $0[seek] } != nil })
        #expect(harness.runtime.renders.firstPTSByGeneration.withLock { $0[seek] } == MediaTime(seconds: 1).nanoseconds)

        try await harness.player.execute(.pause)
        #expect(await harness.wait { session.state == .paused })
        let shown = harness.runtime.renders.lastPTS.load(ordering: .relaxed)
        try await harness.player.execute(.frameStep, FrameStepRequest.forward)
        #expect(await harness.wait { harness.runtime.renders.lastPTS.load(ordering: .relaxed) == shown + MediaTime(value: 1, timescale: 30).nanoseconds })

        try await harness.player.execute(.play)
        #expect(await harness.wait { session.state == .ended })
        #expect(harness.rendered.allSatisfy { $0.surfaceID != nil }, "Zero-copy through the segment")
        #expect(harness.runtime.renders.generationRegressions.load(ordering: .relaxed) == 0)
        #expect((harness.player.statistics.frameSegments.first?.outputFrames ?? 0) >= 30, "From the seek's keyframe to the end at least")
        await session.shutdown()
    }

    /// Adding the first node while playing and removing the last go on from the position; disabling the module that
    /// registers the node's type removes it too.
    @Test func nodesChangeWhilePlaying() async throws {
        let harness = try Self.harness([])
        let session = harness.session
        try await harness.load("h264-aac.mp4")
        #expect(await harness.wait { session.state == .playing && harness.position > 0.2 })
        #expect(harness.player.statistics.frameSegments.isEmpty)

        let before = harness.runtime.renders.lastGeneration.load(ordering: .relaxed)
        try harness.player.set(.renderFrameNodes, to: [Self.passthrough])
        #expect(await harness.wait { harness.runtime.renders.lastGeneration.load(ordering: .relaxed) > before })
        #expect(!harness.player.statistics.frameSegments.isEmpty)
        let added = harness.runtime.renders.lastGeneration.load(ordering: .relaxed)
        #expect((harness.runtime.renders.firstPTSByGeneration.withLock { $0[added] } ?? 0) > 0, "From the position, not the start")

        try harness.player.set(.renderFrameNodes, to: [])
        #expect(await harness.wait { harness.player.statistics.frameSegments.isEmpty })
        try harness.player.set(.renderFrameNodes, to: [Self.passthrough])
        #expect(await harness.wait { !harness.player.statistics.frameSegments.isEmpty })

        try harness.host.setEnabled(false, module: MockFilterModule.id)
        #expect(await harness.wait { harness.player.statistics.frameSegments.isEmpty })
        #expect(harness.player.statistics.nodes.first?.skippedReason == "no node type mock.passthrough")
        #expect(await harness.wait { session.state == .ended })
        #expect(harness.runtime.renders.generationRegressions.load(ordering: .relaxed) == 0)
        #expect(harness.runtime.renders.lastPTS.load(ordering: .relaxed) == MediaTime(value: 59, timescale: 30).nanoseconds)
        await session.shutdown()
    }

    /// A segment that throws is bypassed: playback goes on from the position through the rest, and the statistics say
    /// why.
    @Test func failingSegmentIsBypassed() async throws {
        let harness = try Self.harness([Self.failing, Self.passthrough])
        let session = harness.session
        try await harness.load("h264-aac.mp4")
        #expect(await harness.wait { session.state == .ended })
        let statistics = harness.player.statistics
        #expect(statistics.frameSegments.map(\.runtime) == ["mock-failing", "mock-frame"])
        #expect(statistics.frameSegments.first?.bypassReason == "segment failed at frame 12")
        #expect(statistics.nodes.first?.skippedReason == "segment failed at frame 12")
        #expect(statistics.nodes.last?.segment == 1)
        #expect(harness.runtime.renders.generationRegressions.load(ordering: .relaxed) == 0)
        #expect(harness.runtime.renders.lastPTS.load(ordering: .relaxed) == MediaTime(value: 59, timescale: 30).nanoseconds)
        await session.shutdown()
    }

    /// A Metal segment that doubles the frame rate: exact seeks and frame steps, forward and back, land on its outputs,
    /// between the video's frames too, though those before the landing are not drawn; it plays to the end within the
    /// time checks.
    @Test(.requiresMetal4) func seeksAndStepsLandOnInterpolatedFrames() async throws {
        let harness = Harness(modules: [ModuleEntry(BlendModule.self)])
        try harness.player.set(.renderFrameNodes, to: [["type": .string("mock.blend")]])
        let session = harness.session
        let frame = MediaTime(value: 1, timescale: 60)
        try await harness.load("h264-aac.mp4", paused: true)
        #expect(await harness.wait { !harness.rendered.isEmpty })

        for target in [Int64(60), 91, 46] {
            try await harness.player.execute(.seek, SeekRequest(to: frame * target, mode: .exact))
            let seek = harness.runtime.renders.lastGeneration.load(ordering: .relaxed) + 1
            #expect(await harness.wait { harness.runtime.renders.firstPTSByGeneration.withLock { $0[seek] } != nil })
            #expect(harness.runtime.renders.firstPTSByGeneration.withLock { $0[seek] } == (frame * target).nanoseconds)
            for (step, shown) in [(FrameStepRequest.forward, target + 1), (.backward, target), (.backward, target - 1)] {
                // The seek's frame is drawn before the seek completes, and a step meanwhile is ignored.
                #expect(await harness.wait { session.state != .seeking })
                try await harness.player.execute(.frameStep, step)
                #expect(
                    await harness.wait { harness.runtime.renders.lastPTS.load(ordering: .relaxed) == (frame * shown).nanoseconds },
                    "Target \(target), \(step)"
                )
            }
        }

        try await harness.player.execute(.play)
        #expect(await harness.wait { session.state == .ended })
        let segments = harness.player.statistics.frameSegments
        #expect(segments.map(\.frameRate) == [FrameRate(60)])
        #expect(segments.first.map { $0.bypassReason == nil } == true, "\(segments)")
        #expect(harness.runtime.renders.lastPTS.load(ordering: .relaxed) == (frame * 119).nanoseconds)
        await session.shutdown()
    }
}

/// `FrameTimeline`, which times the outputs of Metal segments, against the checks of the core that would bypass one.
struct FrameTimelineCheckTests {
    /// SplitMix64: the same streams in every run.
    private struct Random: RandomNumberGenerator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var value = state
            value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
            value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
            return value ^ (value >> 31)
        }
    }

    /// Mixed frame durations, holes up to 0.9 s, PTS rounded to milliseconds, and repeated fields on a field grid: no
    /// output breaks the time checks, every generation has an output, and the timeline holds no more frames than its
    /// window.
    @Test func randomStreamsKeepTheirTime() {
        var random = Random(state: 1)
        for stream in 0..<5000 {
            let rate = [FrameRate(24_000, 1001), FrameRate(24), FrameRate(25), FrameRate(30), FrameRate(15)].randomElement(using: &random) ?? FrameRate(24)
            let output = [rate, FrameRate(60_000, 1001), FrameRate(60), FrameRate(120), FrameRate(rate.numerator * 2, rate.denominator)]
                .randomElement(using: &random) ?? rate
            let window = FrameWindow(before: Int.random(in: 0...2, using: &random), after: Int.random(in: 1...4, using: &random))
            let rounds = Bool.random(using: &random)
            let spec = StreamSpec(
                size: PixelSize(width: 64, height: 32), pixelFormat: .nv12, color: .bt709, geometry: .identity,
                frameRate: rate, timeGrid: Bool.random(using: &random) ? FrameRate(60_000, 1001) : nil
            )
            var timeline = FrameTimeline<Void>(window: window, passesInputFrames: Bool.random(using: &random), input: spec, output: output)
            if Bool.random(using: &random) { timeline.reset(landing: Int64.random(in: 0..<3_000_000_000, using: &random)) }
            var validator = FrameTimeValidator(heldInputFrames: window.before + 1 + window.after)

            var remaining = Int.random(in: 1...60, using: &random)
            var pts = MediaTime(value: Int64.random(in: 0..<90_000, using: &random), timescale: 90_000)
            var outputs = 0
            var problem: String?
            loop: while problem == nil {
                switch timeline.next() {
                case .pull:
                    guard remaining > 0 else {
                        timeline.endInput()
                        continue
                    }
                    remaining -= 1
                    // Mostly the nominal duration, at times half, double, or four times it, or a hole after it.
                    let duration = rate.frameDuration * Int64([2, 2, 2, 2, 2, 2, 1, 4, 8].randomElement(using: &random) ?? 2)
                    let half = MediaTime(value: duration.value, timescale: duration.timescale * 2)
                    let input = rounds ? (pts: pts.converted(to: 1000), duration: half.converted(to: 1000)) : (pts: pts, duration: half)
                    let repeatedFields: UInt8 = [0, 1, 2, 4].randomElement(using: &random) ?? 0
                    timeline.append((), pts: input.pts, duration: input.duration, repeatedFields: repeatedFields)
                    validator.input(pts: input.pts, duration: input.duration)
                    pts += half
                    if Int.random(in: 0..<20, using: &random) == 0 { pts += MediaTime(value: Int64.random(in: 0...900, using: &random), timescale: 1000) }
                    if timeline.heldCount > window.before + 1 + window.after { problem = "holds \(timeline.heldCount) frames" }
                case .output(let frame):
                    outputs += 1
                    if !(0..<1).contains(frame.position) { problem = "position \(frame.position)" }
                    if let violation = validator.output(pts: frame.pts, duration: frame.duration) { problem = violation.description }
                case .end:
                    problem = validator.finish()?.description ?? (outputs == 0 ? "no output" : nil)
                    break loop
                }
            }
            #expect(problem == nil, "Stream \(stream): \(rate) to \(output), \(window)")
        }
    }
}
