import FlowController
import FlowDav1d
import FlowEngine
import FlowMedia
import FlowModuleAPI
import FlowModuleHost
import FlowPlayerAPI
import FlowTestSupport
import Testing

/// AV1 through libavformat and dav1d (docs/architecture/engine.md#解碼策略).
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct AV1Tests {
    /// MP4, Matroska, and WebM; 4:2:0 8-bit and 10-bit, film grain, and 4:4:4, zero-copy to the end.
    @Test(arguments: [
        ("av1-aac.mp4", VideoPixelFormat.yuv420p),
        ("av1-10bit-hdr10.mkv", .yuv420p10),
        ("av1-grain.webm", .yuv420p),
        ("av1-yuv444.mkv", .yuv444p),
    ])
    func playsToEnd(_ fixture: String, _ layout: VideoPixelFormat) async throws {
        let harness = Harness(modules: [ModuleEntry(Dav1dModule.self)])
        try await harness.load(fixture)
        #expect(harness.session.activeComponents.videoDecoder == "dav1d")
        #expect(harness.session.displayPlan?.source.pixelFormat == layout)
        #expect(harness.player.statistics.video?.isNativeLayout == true)
        #expect(await harness.wait { harness.session.state == .ended })
        let rendered = harness.rendered
        #expect(rendered.count > 30)
        #expect(rendered.allSatisfy { $0.surfaceID != nil }, "Zero-copy: every frame is IOSurface-backed")
        #expect(rendered.allSatisfy { $0.pixelFormat == layout.cvPixelFormat(range: .limited) })
        #expect(zip(rendered, rendered.dropFirst()).allSatisfy { $0.pts < $1.pts })
        #expect(rendered.last.map { abs($0.pts.seconds - 59.0 / 30) < 0.001 } == true, "Ends on the last frame")
        await harness.session.shutdown()
    }

    /// Color from the sequence header and HDR10 from metadata OBUs reach the Display Graph; an exact seek flushes dav1d
    /// and lands on the target.
    @Test func hdr10ColorAndExactSeek() async throws {
        let harness = Harness(modules: [ModuleEntry(Dav1dModule.self)])
        try await harness.load("av1-10bit-hdr10.mkv")
        #expect(await harness.wait { harness.session.state == .playing && harness.position > 0.3 })
        let color = try #require(harness.session.displayPlan?.source.color)
        #expect(color.primaries == .bt2020 && color.transfer == .smpte2084 && color.matrix == .bt2020NCL)

        let before = harness.rendered.last?.generation
        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 1.2), mode: .exact))
        #expect(await harness.waitForRestart(after: before))
        let generation = try #require(harness.rendered.last?.generation)
        #expect(harness.rendered.first { $0.generation == generation }?.pts == MediaTime(seconds: 1.2))
        #expect(await harness.wait { harness.session.state == .ended })
        await harness.session.shutdown()
    }

    /// Without FlowDav1d nothing decodes AV1: VideoToolbox and libavcodec decline it, and the audio plays alone.
    @Test func withoutDav1dOnlyTheAudioPlays() async throws {
        let harness = Harness()
        try await harness.load("av1-aac.mp4")
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(harness.session.activeComponents.videoDecoder == nil)
        #expect(harness.session.activeComponents.audioDecoder == "ffmpeg-audio")
        #expect(harness.rendered.isEmpty)
        await harness.session.shutdown()
    }
}
