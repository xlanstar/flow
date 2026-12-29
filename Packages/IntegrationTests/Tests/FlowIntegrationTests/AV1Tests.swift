import CoreVideo
import FlowComponents
import FlowController
import FlowDav1d
import FlowEngine
import FlowMedia
import FlowModuleAPI
import FlowModuleHost
import FlowPlayerAPI
import FlowTestSupport
import FlowVideoToolbox
import Synchronization
import Testing

/// Records the luma plane of each pushed frame.
private final class LumaSink: FrameSink {
    let planes = Mutex<[[UInt8]]>([])

    func push(_ frame: VideoFrame) {
        let buffer = frame.pixelBuffer
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
        let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let plane = (0..<CVPixelBufferGetHeightOfPlane(buffer, 0)).flatMap { row in
            UnsafeRawBufferPointer(start: base + row * bytesPerRow, count: width)
        }
        planes.withLock { $0.append(plane) }
    }

    func framesInFlightDidDecrease() {}
}

/// AV1 through libavformat, VideoToolbox on chips with an AV1 decoder, and dav1d (docs/architecture/engine.md#decoding).
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct AV1Tests {
    /// dav1d alone, as on chips without an AV1 hardware decoder.
    func softwareHarness() throws -> Harness {
        let harness = Harness(modules: [ModuleEntry(Dav1dModule.self)])
        try harness.host.setEnabled(false, module: VideoToolboxModule.id)
        return harness
    }

    func checkPlayback(_ harness: Harness, _ layout: VideoPixelFormat, native: Bool) async {
        #expect(harness.session.displayPlan?.source.pixelFormat == layout)
        #expect(harness.player.statistics.video?.isNativeLayout == native)
        #expect(await harness.wait { harness.session.state == .ended })
        let rendered = harness.rendered
        #expect(rendered.count + harness.skipped > 30)
        #expect(rendered.allSatisfy { $0.surfaceID != nil }, "Zero-copy: every frame is IOSurface-backed")
        #expect(rendered.allSatisfy { $0.pixelFormat == layout.cvPixelFormat(range: .limited) })
        #expect(zip(rendered, rendered.dropFirst()).allSatisfy { $0.pts < $1.pts })
        #expect(rendered.last.map { abs($0.pts.seconds - 59.0 / 30) < 0.001 } == true, "Ends on the last frame")
    }

    /// dav1d: MP4, Matroska, and WebM; 4:2:0 8-bit and 10-bit, film grain, and 4:4:4, zero-copy to the end.
    @Test(arguments: [
        ("av1-aac.mp4", VideoPixelFormat.yuv420p),
        ("av1-10bit-hdr10.mkv", .yuv420p10),
        ("av1-grain.webm", .yuv420p),
        ("av1-yuv444.mkv", .yuv444p),
    ])
    func softwarePlaysToEnd(_ fixture: String, _ layout: VideoPixelFormat) async throws {
        let harness = try softwareHarness()
        try await harness.load(fixture)
        #expect(harness.session.activeComponents.videoDecoder == "dav1d")
        await checkPlayback(harness, layout, native: true)
        await harness.session.shutdown()
    }

    /// VideoToolbox takes Main (4:2:0, monochrome) over dav1d, as hardware; High (4:4:4) stays with dav1d.
    @Test(.requiresHardwareAV1, arguments: [
        ("av1-aac.mp4", "videotoolbox", VideoPixelFormat.nv12, true),
        ("av1-10bit-hdr10.mkv", "videotoolbox", .p010, false),
        ("av1-grain.webm", "videotoolbox", .nv12, true),
        ("av1-10bit-gray.mp4", "videotoolbox", .gray10, true),
        ("av1-yuv444.mkv", "dav1d", .yuv444p, true),
    ])
    func hardwarePlaysToEnd(_ fixture: String, _ decoder: String, _ layout: VideoPixelFormat, _ native: Bool) async throws {
        let harness = Harness(modules: [ModuleEntry(Dav1dModule.self)])
        try await harness.load(fixture)
        #expect(harness.session.activeComponents.videoDecoder == decoder)
        await checkPlayback(harness, layout, native: native)
        await harness.session.shutdown()
    }

    /// Color from the sequence header and HDR10 from metadata OBUs reach the Display Graph; an exact seek flushes the
    /// decoder and lands on the target.
    func checkHDR10ColorAndExactSeek(_ harness: Harness, decoder: String) async throws {
        try await harness.load("av1-10bit-hdr10.mkv")
        #expect(harness.session.activeComponents.videoDecoder == decoder)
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

    @Test func softwareHDR10ColorAndExactSeek() async throws {
        try await checkHDR10ColorAndExactSeek(softwareHarness(), decoder: "dav1d")
    }

    @Test(.requiresHardwareAV1)
    func hardwareHDR10ColorAndExactSeek() async throws {
        try await checkHDR10ColorAndExactSeek(Harness(modules: [ModuleEntry(Dav1dModule.self)]), decoder: "videotoolbox")
    }

    /// VideoToolbox applies film grain as dav1d does: every frame's luma is the same, bit for bit.
    @Test(.requiresHardwareAV1)
    func hardwareFilmGrainMatchesDav1d() throws {
        let harness = Harness(modules: [ModuleEntry(Dav1dModule.self)])
        func luma(_ decoder: String) throws -> [[UInt8]] {
            let demuxer = try #require(harness.store.demuxerFactories.first { $0.id == "ffmpeg" })
                .make(MemorySource(data: Fixtures.data("av1-grain.webm"), name: "av1-grain.webm"), opener: NoMediaOpener())
            demuxer.setEnabledTracks([0])
            guard case .video(let format) = demuxer.tracks[0].format else { throw MockError(description: "no video") }
            let sink = LumaSink()
            let decoder = try #require(harness.store.videoDecoderFactories.first { $0.id == decoder })
                .make(format, accepting: Set(VideoPixelFormat.allCases), heldFrames: 8, sink: sink)
            while let packet = try demuxer.readPacket() { try decoder.decode(packet) }
            try decoder.drain()
            return sink.planes.withLock { $0 }
        }
        let hardware = try luma("videotoolbox")
        let software = try luma("dav1d")
        #expect(hardware.count == 60 && software.count == 60)
        #expect(hardware == software)
    }

    /// Without FlowDav1d and VideoToolbox nothing decodes AV1: libavcodec declines it, and the audio plays alone.
    @Test func withoutAV1DecodersOnlyTheAudioPlays() async throws {
        let harness = Harness()
        try harness.host.setEnabled(false, module: VideoToolboxModule.id)
        try await harness.load("av1-aac.mp4")
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(harness.session.activeComponents.videoDecoder == nil)
        #expect(harness.session.activeComponents.audioDecoder == "ffmpeg-audio")
        #expect(harness.rendered.isEmpty)
        await harness.session.shutdown()
    }

    /// VideoToolbox failing mid-stream hands over to dav1d, which writes another layout: the Display Graph is
    /// recompiled and playback goes on from the position.
    @Test(.requiresHardwareAV1)
    func hardwareFailureFallsBackToDav1d() async throws {
        let harness = Harness(modules: [ModuleEntry(Dav1dModule.self)])
        let videoToolbox = try #require(harness.store.videoDecoderFactories.first { $0.id == "videotoolbox" })
        try harness.host.setEnabled(false, module: VideoToolboxModule.id)
        let owner = RegistrationOwner(id: "failing")
        harness.store.add(owner, at: .first)
        try harness.store.makeRegistrar(owner: owner).register(FailingFactory(base: videoToolbox))

        try await harness.load("av1-aac.mp4")
        #expect(harness.session.activeComponents.videoDecoder == "failing-videotoolbox")
        #expect(await harness.wait { harness.session.activeComponents.videoDecoder == "dav1d" })
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(harness.session.displayPlan?.source.pixelFormat == .yuv420p)
        let rendered = harness.rendered
        #expect(rendered.contains { $0.pixelFormat == VideoPixelFormat.nv12.cvPixelFormat(range: .limited) })
        #expect(rendered.contains { $0.pixelFormat == VideoPixelFormat.yuv420p.cvPixelFormat(range: .limited) })
        #expect(rendered.allSatisfy { $0.surfaceID != nil })
        #expect(rendered.last.map { abs($0.pts.seconds - 59.0 / 30) < 0.001 } == true, "Ends on the last frame")
        await harness.session.shutdown()
    }
}
