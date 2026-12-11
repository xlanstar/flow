import FlowController
import FlowEngine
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
}
