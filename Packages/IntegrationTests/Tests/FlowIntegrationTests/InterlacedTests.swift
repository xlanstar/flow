import FlowComponents
import FlowEngine
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import FlowTestSupport
import Synchronization
import Testing

/// Interlaced and soft-telecined clips through the real modules: frames reach the display with their fields
/// (docs/architecture/engine.md#core-protocols).
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct InterlacedTests {
    /// VideoToolbox's `make` fails for interlaced H.264, so loading falls back to libavcodec (docs/codecs.md#video), which
    /// plays it to the end.
    @Test(.lacksHardwareInterlacedH264, arguments: [("h264-1080i-tff.mp4", 30), ("h264-1080i-tff.ts", 12)])
    func interlacedH264FallsBackToSoftware(_ fixture: String, _ frames: Int) async throws {
        let harness = Harness()
        try await harness.load(fixture)
        #expect(harness.session.activeComponents.videoDecoder == "ffmpeg-video")
        #expect(await harness.wait { harness.session.state == .ended })
        let rendered = harness.rendered
        #expect(!rendered.isEmpty)
        #expect(rendered.allSatisfy { $0.fields == FrameFields(order: .topFieldFirst) })
        #expect(rendered.allSatisfy { $0.size == PixelSize(width: 1920, height: 1080) })
        let presenter = try #require(harness.store.presenterFactories.lazy.compactMap { $0 as? MockPresenterFactory }.first?.last)
        #expect(presenter.frameRateRanges.withLock { $0 }.contains { abs($0.preferred - 30) < 0.1 }, "Paced on 29.97 fps")
        let last = Double(frames - 1) * 1001 / 30_000
        #expect(rendered.last.map { abs($0.pts.seconds - last) < 0.001 } == true, "Ends on the last frame")
        await harness.session.shutdown()
    }

    /// MPEG-2 decodes in software only.
    @Test func interlacedMPEG2PlaysToEnd() async throws {
        let harness = Harness()
        try await harness.load("mpeg2-480i-tff.mkv")
        #expect(harness.session.activeComponents.videoDecoder == "ffmpeg-video")
        #expect(await harness.wait { harness.session.state == .ended })
        let rendered = harness.rendered
        #expect(!rendered.isEmpty)
        #expect(rendered.allSatisfy { $0.fields == FrameFields(order: .topFieldFirst) })
        await harness.session.shutdown()
    }

    /// Soft telecine plays on the hardware decoder: progressive frames, every other one repeating a field, at the
    /// container's 3:2 times, paced on the 59.94 Hz field grid (a 60 Hz link on the mock's 120 Hz display).
    @Test(arguments: ["h264-480i-soft-telecine.ts", "h264-480i-soft-telecine.mp4"])
    func softTelecinePlaysInHardware(_ fixture: String) async throws {
        let harness = Harness()
        try await harness.load(fixture)
        #expect(harness.session.activeComponents.videoDecoder == "videotoolbox")
        #expect(await harness.wait { harness.session.state == .ended })
        let presenter = try #require(harness.store.presenterFactories.lazy.compactMap { $0 as? MockPresenterFactory }.first?.last)
        #expect(presenter.frameRateRanges.withLock { $0 }.contains { abs($0.preferred - 60) < 0.1 })
        let rendered = harness.rendered
        #expect(!rendered.isEmpty)
        #expect(rendered.allSatisfy { $0.fields.order == .progressive })
        // Fields of 3, 2, 3, 2, ...: film frame N starts after (5N + 1) / 2 of them, and even ones repeat a field.
        let field = 1001.0 / 60_000
        #expect(rendered.allSatisfy { frame in
            let index = Int((frame.pts.seconds / field * 2 / 5).rounded())
            let start = Double((5 * index + 1) / 2) * field
            return frame.fields.repeatedFields == (index.isMultiple(of: 2) ? 1 : 0) && abs(frame.pts.seconds - start) < 0.001
        })
        await harness.session.shutdown()
    }
}
