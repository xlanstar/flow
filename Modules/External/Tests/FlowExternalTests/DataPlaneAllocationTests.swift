@testable import FlowExternal
import FlowMedia
import FlowModuleAPI
import FlowTestSupport
import Testing

/// The adapters add no allocation per packet or frame to what the module makes (docs/benchmark.md#抽象化稅): the module
/// here reuses its packet buffer, reference, and pixel buffer, and the sinks keep nothing.
@MainActor
struct DataPlaneAllocationTests {
    @Test func readingDecodingAndPushingAllocateNothing() async throws {
        let module = try await ActivatedModule()
        let demuxer = try module.demuxers.make(module.open("test://static"), opener: NoMediaOpener())
        demuxer.setEnabledTracks([0, 1])
        let video = try module.videoDecoders.make(
            VideoFormat(codec: CodecID("flowtest"), chromaFormat: .yuv420, chromaBitDepth: 8, size: PixelSize(width: 64, height: 48)),
            accepting: [.nv12], heldFrames: 4, sink: DiscardingFrameSink()
        )
        let audio = try module.audioDecoders.make(
            AudioFormat(codec: CodecID("flowtest-pcm"), sampleRate: 48_000, channelLayout: .stereo),
            output: PCMFormat(sampleRate: 48_000, channelCount: 2), sink: DiscardingPCMSink()
        )
        let pushed = PacketBytes(Array("P000".utf8))
        let videoPacket = pushed.packet()
        let audioPacket = PacketBytes([51, 1, 0, 0]).packet(track: 1)
        // Warm up: the reused pixel buffer, and lazily made statics.
        _ = try demuxer.readPacket()
        try video.decode(videoPacket)
        try audio.decode(audioPacket)

        var packets = 0
        let allocations = try module.fixture.allocations {
            // Not `for … in 0..<n`: unoptimized, its iterator allocates.
            var round = 0
            while round < 200 {
                round += 1
                if try demuxer.readPacket() != nil { packets += 1 }
                try video.decode(videoPacket)
                try audio.decode(audioPacket)
            }
        }
        try #require(allocations != nil, "another malloc logger is installed")
        #expect(packets == 200)
        #expect(allocations == 0)
    }
}
