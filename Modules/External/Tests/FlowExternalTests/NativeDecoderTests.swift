@testable import FlowExternal
import CoreVideo
import FlowMedia
import FlowModuleABI
import FlowModuleAPI
import Testing

@MainActor
struct NativeVideoDecoderTests {
    let module: ActivatedModule
    let format = VideoFormat(codec: CodecID("flowtest"), chromaFormat: .yuv420, chromaBitDepth: 8, size: PixelSize(width: 32, height: 16))

    init() async throws {
        module = try await ActivatedModule()
    }

    private func make(_ format: VideoFormat? = nil, sink: RecordingFrameSink = RecordingFrameSink()) throws -> any VideoDecoder {
        try module.videoDecoders.make(format ?? self.format, accepting: [.nv12, .p010], heldFrames: 6, sink: sink)
    }

    @Test func supportCarriesTheModulesReason() {
        let factory = module.videoDecoders
        #expect(factory.support(for: format, accepting: [.nv12]) == .software)
        #expect(factory.support(for: format, accepting: [.p010]) == .none(reason: "NV12 is not accepted"))
        var other = format
        other.codec = .h264
        #expect(factory.support(for: other, accepting: [.nv12]) == .none(reason: "only flowtest"))
    }

    @Test func makeNegotiatesTheConfiguration() throws {
        let decoder = try make()
        #expect(decoder.outputFormat == .nv12)
        #expect(decoder.outputIsNative)
        #expect(decoder.outputDelay == 1)
        #expect(decoder.framesInFlight == 0)
        #expect(module.fixture.counter("held_frames") == 6)
        #expect(module.fixture.counter("background") == 0)
        _ = try module.videoDecoders.makeBackground(format, accepting: [.nv12], heldFrames: 2, sink: RecordingFrameSink())
        #expect(module.fixture.counter("background") == 1)
    }

    @Test func refusesAnOutputFormatNotAccepted() {
        var bad = format
        bad.codec = CodecID("flowtest-bad")
        #expect(throws: NativeModuleError.invalid("output format \(0x4247_5241) is not accepted")) { try make(bad) }
        #expect(module.fixture.counter("video_destroy") == 1)
    }

    @Test func pushesFramesAndHoldsThePacketMeanwhile() throws {
        let sink = RecordingFrameSink()
        let decoder = try make(sink: sink)
        weak var firstBytes: PacketBytes?
        do {
            let bytes = PacketBytes([7, 0, 0, 0])
            firstBytes = bytes
            try decoder.decode(bytes.packet(index: 3, generation: 2))
        }
        #expect(firstBytes != nil)
        #expect(sink.frames.isEmpty)
        try decoder.decode(PacketBytes([9, 0, 0, 0]).packet(index: 4, generation: 2))
        #expect(firstBytes == nil)
        try decoder.drain()

        let frames = sink.frames
        #expect(frames.map(\.pts) == [MediaTime(value: 3, timescale: 25), MediaTime(value: 4, timescale: 25)])
        #expect(frames.map(\.duration) == [MediaTime(value: 1, timescale: 25), MediaTime(value: 1, timescale: 25)])
        #expect(frames.map(\.generation) == [2, 2])
        let frame = try #require(frames.first)
        #expect(frame.color == ColorInfo(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL, range: .full, chromaLocation: .topLeft))
        #expect(frame.geometry == FrameGeometry(rotation: .clockwise90, mirrored: true, pixelAspectRatio: PixelAspectRatio(4, 3)))
        let buffer = frame.pixelBuffer
        #expect(CVPixelBufferGetIOSurface(buffer) != nil)
        #expect(CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        #expect(CVPixelBufferGetWidth(buffer) == 32 && CVPixelBufferGetHeight(buffer) == 16)
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        #expect(CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.load(as: UInt8.self) == 7)
        CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
    }

    @Test func flushDropsTheHeldFrameAndPacket() throws {
        let sink = RecordingFrameSink()
        let decoder = try make(sink: sink)
        weak var weakBytes: PacketBytes?
        do {
            let bytes = PacketBytes([1, 0, 0, 0])
            weakBytes = bytes
            try decoder.decode(bytes.packet())
        }
        decoder.flush()
        #expect(weakBytes == nil)
        #expect(module.fixture.counter("video_flush") == 1)
        try decoder.drain()
        #expect(sink.frames.isEmpty)
    }

    @Test func errorsKeepTheirMeaning() throws {
        let decoder = try make()
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_FAILED, message: "corrupt packet")) {
            try decoder.decode(PacketBytes(Array("E000".utf8)).packet())
        }
        #expect(throws: VideoDecoderError.resetRequired) { try decoder.decode(PacketBytes(Array("R000".utf8)).packet()) }
    }

    @Test func dropsAFrameOutsideTheABI() throws {
        let sink = RecordingFrameSink()
        let decoder = try make(sink: sink)
        try decoder.decode(PacketBytes(Array("N000".utf8)).packet())
        #expect(sink.frames.isEmpty)
        #expect(sink.decreases == 1)
    }

    @Test(arguments: ["W000", "M000"])
    func dropsAFrameNotIOSurfaceBackedInTheOutputFormat(_ packet: String) throws {
        let sink = RecordingFrameSink()
        let decoder = try make(sink: sink)
        try decoder.decode(PacketBytes(Array(packet.utf8)).packet())
        #expect(sink.frames.isEmpty)
        #expect(sink.decreases == 1)
    }

    @Test func pushesAFullRangeFrame() throws {
        let sink = RecordingFrameSink()
        let decoder = try make(sink: sink)
        try decoder.decode(PacketBytes(Array("F000".utf8)).packet())
        #expect(sink.frames.map { CVPixelBufferGetPixelFormatType($0.pixelBuffer) } == [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange])
        #expect(sink.decreases == 0)
    }

    @Test func destroyedWhenReleased() throws {
        _ = try make()
        #expect(module.fixture.counter("video_destroy") == 1)
    }
}

@MainActor
struct NativeAudioDecoderTests {
    let module: ActivatedModule
    let format = AudioFormat(codec: CodecID("flowtest-pcm"), sampleRate: 48_000, channelLayout: .stereo)
    let output = PCMFormat(sampleRate: 48_000, channelCount: 2)

    init() async throws {
        module = try await ActivatedModule()
    }

    @Test func supportCarriesTheModulesReason() {
        #expect(module.audioDecoders.support(for: format) == .software)
        let aac = AudioFormat(codec: .aac, sampleRate: 48_000, channelLayout: .stereo)
        #expect(module.audioDecoders.support(for: aac) == .none(reason: "only flowtest-pcm"))
    }

    @Test func writesPCMToTheSink() throws {
        let sink = RecordingPCMSink()
        let decoder = try module.audioDecoders.make(format, output: output, sink: sink)
        try decoder.decode(PacketBytes([51, 1, 0, 0]).packet(track: 1, index: 2))
        try decoder.decode(PacketBytes([102, 1, 0, 0]).packet(track: 1, index: 3, trimStart: 2))
        try decoder.drain()
        #expect(sink.writes.map(\.samples) == [Array(repeating: 0.2, count: 8), Array(repeating: 0.4, count: 4), [0, 0]])
        #expect(sink.writes.map(\.pts) == [MediaTime(value: 2, timescale: 25), MediaTime(value: 3, timescale: 25), nil])
    }

    @Test func failuresCarryTheModulesMessage() throws {
        let decoder = try module.audioDecoders.make(format, output: output, sink: RecordingPCMSink())
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_FAILED, message: "corrupt packet")) {
            try decoder.decode(PacketBytes(Array("E000".utf8)).packet())
        }
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_FAILED, message: "1 to 8 channels")) {
            try module.audioDecoders.make(format, output: PCMFormat(sampleRate: 48_000, channelCount: 9), sink: RecordingPCMSink())
        }
    }

    @Test func passthroughFormat() {
        let eac3 = AudioFormat(codec: .eac3, sampleRate: 48_000, channelLayout: .unknown(count: 6))
        #expect(module.audioDecoders.passthroughFormat(for: eac3) == PCMFormat(sampleRate: 192_000, channelCount: 2, passthrough: .eac3))
        #expect(module.audioDecoders.passthroughFormat(for: format) == nil)
    }

    @Test func destroyedWhenReleased() throws {
        _ = try module.audioDecoders.make(format, output: output, sink: RecordingPCMSink())
        #expect(module.fixture.counter("audio_destroy") == 1)
    }
}

@MainActor
struct NativeSubtitleDecoderTests {
    let module: ActivatedModule

    init() async throws {
        module = try await ActivatedModule()
    }

    @Test func supportCarriesTheModulesReason() {
        #expect(module.subtitleDecoders.support(for: SubtitleFormat(codec: CodecID("flowtest-ass"))) == .software)
        #expect(module.subtitleDecoders.support(for: SubtitleFormat(codec: .subrip)) == .none(reason: "only flowtest-ass and flowtest-bitmap"))
    }

    @Test func decodesASSEvents() throws {
        let decoder = try module.subtitleDecoders.make(SubtitleFormat(codec: CodecID("flowtest-ass")))
        #expect(decoder.kind == .ass)
        #expect(decoder.assHeader == "[Script Info]\nScriptType: v4.00+\n")
        var events: [SubtitleEvent] = []
        try decoder.decode(PacketBytes([1, 2, 0, 0]).packet(track: 2, index: 5), into: &events)
        guard case .ass(let event) = try #require(events.first) else { Issue.record("not ASS"); return }
        #expect(events.count == 1)
        #expect(event.pts == MediaTime(value: 5, timescale: 25))
        #expect(event.duration == MediaTime(value: 1, timescale: 25))
        #expect(event.line == "0,0,Default,,0,0,0,,Synthetic")
    }

    @Test func decodesBitmapEvents() throws {
        let decoder = try module.subtitleDecoders.make(SubtitleFormat(codec: CodecID("flowtest-bitmap")))
        #expect(decoder.kind == .bitmap)
        #expect(decoder.assHeader == nil)
        var events: [SubtitleEvent] = []
        try decoder.decode(PacketBytes([1, 2, 0, 0]).packet(track: 2, index: 5), into: &events)
        guard case .bitmap(let event) = try #require(events.first) else { Issue.record("not bitmap"); return }
        #expect(event.pts == MediaTime(value: 5, timescale: 25))
        #expect(event.duration == nil)
        #expect(event.canvasSize == PixelSize(width: 640, height: 480))
        #expect(event.rects.map(\.frame) == [PixelRect(x: 10, y: 20, width: 2, height: 2)])
        #expect(event.rects.first?.stride == 8)
        #expect(event.rects.first?.pixels.prefix(8) == [255, 255, 255, 255, 0, 0, 0, 255])
    }

    @Test func failuresCarryTheModulesMessage() throws {
        let decoder = try module.subtitleDecoders.make(SubtitleFormat(codec: CodecID("flowtest-ass")))
        var events: [SubtitleEvent] = []
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_FAILED, message: "corrupt packet")) {
            try decoder.decode(PacketBytes(Array("E000".utf8)).packet(), into: &events)
        }
    }

    @Test func destroyedWhenReleased() throws {
        _ = try module.subtitleDecoders.make(SubtitleFormat(codec: CodecID("flowtest-ass")))
        #expect(module.fixture.counter("subtitle_destroy") == 1)
    }
}
