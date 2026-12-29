import FlowComponents
import FlowController
import FlowEngine
import FlowFFmpeg
import FlowMedia
import FlowModuleAPI
import FlowModuleHost
import FlowPlayerAPI
import FlowTestSupport
import FlowVideoToolbox
import Synchronization
import Testing

/// A decoder whose `decode` throws after `failsAfter` packets, as one that cannot go on would.
final class FailingDecoder: VideoDecoder {
    let base: any VideoDecoder
    let failsAfter: Int
    private var packets = 0

    init(_ base: any VideoDecoder, failsAfter: Int) {
        self.base = base
        self.failsAfter = failsAfter
    }

    var outputFormat: VideoPixelFormat { base.outputFormat }
    var outputIsNative: Bool { base.outputIsNative }
    var framesInFlight: Int { base.framesInFlight }
    var outputDelay: Int { base.outputDelay }

    func decode(_ packet: Packet) throws {
        packets += 1
        if packets > failsAfter { throw MockError(description: "decoder lost") }
        try base.decode(packet)
    }

    func drain() throws { try base.drain() }
    func flush() { base.flush() }
}

/// A factory whose decoders fail mid-stream.
struct FailingFactory: VideoDecoderFactory {
    let base: any VideoDecoderFactory
    var id: String { "failing-\(base.id)" }

    func support(for format: VideoFormat, accepting: Set<VideoPixelFormat>) -> DecoderSupport {
        base.support(for: format, accepting: accepting)
    }

    func make(_ format: VideoFormat, accepting: Set<VideoPixelFormat>, heldFrames: Int, sink: any FrameSink) throws -> any VideoDecoder {
        try FailingDecoder(base.make(format, accepting: accepting, heldFrames: heldFrames, sink: sink), failsAfter: 20)
    }
}

/// libavcodec software decoding (docs/architecture/engine.md#decoding) through the real modules.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct SoftwareDecodingTests {
    /// Codecs and layouts VideoToolbox does not decode play in software, zero-copy, to the end.
    @Test(arguments: [
        ("vp8.webm", VideoPixelFormat.yuv420p),
        ("mpeg2.mkv", .yuv420p),
        ("mpeg2.ts", .yuv420p),
        ("mpeg4.mp4", .yuv420p),
        ("vp9-yuv444.webm", .yuv444p),
        ("h264-10bit-yuv422.mp4", .yuv422p10),
        ("hevc12-yuv422.mp4", .yuv422p12),
        ("h264-gbr.mp4", .gbrp),
        ("vp9-gbr.webm", .gbrp),
        ("vp9-10bit-gbr.webm", .gbrp10),
    ])
    func playsToEnd(_ fixture: String, _ layout: VideoPixelFormat) async throws {
        let harness = Harness()
        try await harness.load(fixture)
        #expect(harness.session.activeComponents.videoDecoder == "ffmpeg-video")
        #expect(harness.session.displayPlan?.source.pixelFormat == layout)
        #expect(harness.player.statistics.video?.isNativeLayout == true)
        #expect(await harness.wait { harness.session.state == .ended })
        let rendered = harness.rendered
        #expect(rendered.count + harness.skipped > 30)
        #expect(rendered.allSatisfy { $0.surfaceID != nil }, "Zero-copy: every frame is IOSurface-backed")
        #expect(rendered.allSatisfy { $0.pixelFormat == layout.cvPixelFormat(range: .limited) })
        #expect(zip(rendered, rendered.dropFirst()).allSatisfy { $0.pts < $1.pts })
        #expect(rendered.last.map { abs($0.pts.seconds - 59.0 / 30) < 0.001 } == true, "Ends on the last frame")
        await harness.session.shutdown()
    }

    /// VideoToolbox failing mid-stream hands over to libavcodec, which writes another layout: the Display Graph is
    /// recompiled and playback goes on from the position.
    @Test func videoToolboxFailureFallsBackToSoftware() async throws {
        let harness = Harness()
        let videoToolbox = try #require(harness.store.videoDecoderFactories.first { $0.id == "videotoolbox" })
        try harness.host.setEnabled(false, module: VideoToolboxModule.id)
        let owner = RegistrationOwner(id: "failing")
        harness.store.add(owner, at: .first)
        try harness.store.makeRegistrar(owner: owner).register(FailingFactory(base: videoToolbox))

        try await harness.load("h264-video-only.mp4")
        #expect(harness.session.activeComponents.videoDecoder == "failing-videotoolbox")
        #expect(harness.session.displayPlan?.source.pixelFormat == .nv12)
        #expect(await harness.wait { harness.session.activeComponents.videoDecoder == "ffmpeg-video" })
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(harness.session.displayPlan?.source.pixelFormat == .yuv420p)
        let rendered = harness.rendered
        #expect(rendered.contains { $0.pixelFormat == VideoPixelFormat.nv12.cvPixelFormat(range: .limited) })
        #expect(rendered.contains { $0.pixelFormat == VideoPixelFormat.yuv420p.cvPixelFormat(range: .limited) })
        #expect(rendered.allSatisfy { $0.surfaceID != nil })
        #expect(harness.runtime.renders.generationRegressions.load(ordering: .relaxed) == 0)
        #expect(rendered.last.map { abs($0.pts.seconds - 59.0 / 30) < 0.001 } == true, "Ends on the last frame")
        await harness.session.shutdown()
    }
}
