import CoreVideo
import FlowModuleSDK
import FlowModuleSDKTesting
import Foundation
import Testing

/// The sample module, activated.
@MainActor
struct ActivatedSample {
    let host: TestHost

    init() throws {
        host = try TestHost(SampleModule.self)
        try host.activate()
    }

    func open(_ url: String) throws -> TestMediaSource {
        try host.open(#require(URL(string: url)))
    }

    func demuxer(_ url: String = "test://media", tracks: Set<Int> = [0, 1, 2]) throws -> TestDemuxer {
        let demuxer = try host.demuxers[0].make(open(url))
        demuxer.setEnabledTracks(tracks)
        return demuxer
    }
}

/// The first byte of `buffer`'s first plane.
func firstByte(of buffer: CVPixelBuffer) -> UInt8? {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    return CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.load(as: UInt8.self)
}

/// Bytes in memory, as Flow's own sources serve them.
struct BytesSource: MediaSource {
    let url: URL
    let bytes: [UInt8]

    var isSeekable: Bool { true }
    var length: Int64? { Int64(bytes.count) }

    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int {
        guard offset < bytes.count else { return 0 }
        let count = min(buffer.count, bytes.count - Int(offset))
        buffer.copyBytes(from: bytes[Int(offset)..<Int(offset) + count])
        return count
    }
}

/// Registers a `test` source that fails every URL before the sample's.
final class TwoSourcesModule: FlowModule {
    init(host: ModuleHost) {}

    func activate(_ components: ComponentRegistry) throws {
        try components.register(RefusingSourceFactory())
        try components.register(SampleSourceFactory())
    }
}

struct RefusingSourceFactory: MediaSourceFactory {
    let id = "\(sampleModuleID).refusing"
    let schemes: Set<String> = ["test"]

    func open(_ url: URL) throws -> SampleSource {
        throw ModuleError(.failed, "refused \(url.absoluteString)")
    }
}

@MainActor
struct MediaSourceTests {
    let sample: ActivatedSample

    init() throws {
        sample = try ActivatedSample()
    }

    @Test func readsTheModulesBytes() throws {
        let source = try sample.open("test://media")
        #expect(source.url.absoluteString == "test://media")
        #expect(source.isSeekable)
        #expect(source.length == 9)
        #expect(try source.read(count: 16, at: 4) == Array("TEST".utf8) + [4])
        #expect(try source.read(count: 16, at: 9) == [])
        #expect(throws: ModuleError(.failed, "negative offset")) { try source.read(count: 1, at: -1) }
    }

    /// As Flow: by scheme, in any case.
    @Test func opensByScheme() throws {
        #expect(try sample.open("TEST2://media").url.absoluteString == "TEST2://media")
        #expect(throws: ModuleError(.failed, "no media source for smb:")) { try sample.open("smb://media") }
    }

    /// As Flow: the next source of the scheme after one fails; the last one's error if all do.
    @Test func opensWithTheNextSourceAfterAFailure() throws {
        let host = try TestHost(TwoSourcesModule.self)
        try host.activate()
        #expect(try host.open(#require(URL(string: "test://media"))).length == 9)
        #expect(throws: ModuleError(.failed, "cannot open test://fail")) { try host.open(#require(URL(string: "test://fail"))) }
    }

    @Test func cancelFailsLaterReads() throws {
        let source = try sample.open("test://media")
        source.cancel()
        var bytes = [UInt8](repeating: 0, count: 4)
        #expect(throws: ModuleError(.failed, "cancelled")) { try bytes.withUnsafeMutableBytes { try source.read(into: $0, at: 0) } }
    }

    @Test func openFailureCarriesTheModulesMessage() {
        #expect(throws: ModuleError(.failed, "cannot open test://fail")) { try sample.open("test://fail") }
    }
}

@MainActor
struct DemuxerTests {
    let sample: ActivatedSample

    init() throws {
        sample = try ActivatedSample()
    }

    private func readAll(_ demuxer: TestDemuxer) throws -> [TestPacket] {
        var packets: [TestPacket] = []
        while let packet = try demuxer.readPacket() {
            packets.append(packet)
        }
        return packets
    }

    @Test func probesThroughFlowsSource() throws {
        let factory = sample.host.demuxers[0]
        #expect(try factory.probe(sample.open("test://media")) == .certain)
        #expect(try factory.probe(sample.open("test://other")) == .unsupported)
        #expect(throws: ModuleError(.failed, "not synthetic media")) {
            try factory.make(BytesSource(url: #require(URL(string: "memory://other")), bytes: []))
        }
    }

    /// Every field crosses the ABI and back unchanged.
    @Test func tracksAndAttachmentsRoundTrip() throws {
        let demuxer = try sample.demuxer()
        #expect(demuxer.tracks == SampleDemuxer.tracks)
        #expect(demuxer.attachments == [Attachment(name: "font.ttf", mimeType: "font/ttf", data: Array("ttf".utf8))])
    }

    @Test func readsPacketsOfEnabledTracks() throws {
        let demuxer = try sample.demuxer()
        let packets = try readAll(demuxer)
        #expect(packets.map(\.trackIndex) == Array(repeating: [0, 1, 2], count: 4).flatMap(\.self))
        let audio = packets[1]
        #expect(audio.pts == MediaTime(value: 0, timescale: 25))
        #expect(audio.duration == MediaTime(value: 1, timescale: 25))
        #expect(audio.trim == SampleTrim(start: 2))
        #expect(audio.isKeyframe)
        #expect(audio.bytes == [0, 1, 0, 0])
        #expect(audio.padding == 8)

        demuxer.setEnabledTracks([0])
        try demuxer.seek(to: MediaTime(value: 80, timescale: 1000), mode: .exact)
        #expect(try readAll(demuxer).map(\.pts) == (2..<4).map { MediaTime(value: $0, timescale: 25) })
        #expect(throws: ModuleError(.failed, "seek past the end")) { try demuxer.seek(to: MediaTime(value: 1, timescale: 1), mode: .keyframe) }
    }

    @Test func packetOwnersAreHostReferences() throws {
        let demuxer = try sample.demuxer(tracks: [0])
        var packets = try readAll(demuxer)
        #expect(sample.host.liveReferences == 4)
        packets.removeFirst()
        #expect(sample.host.liveReferences == 3)
        packets.removeAll()
        #expect(sample.host.liveReferences == 0)
    }

    /// test://static's packets share one reference, which outlives the demuxer while a packet holds it.
    @Test func staticPacketsShareTheirOwner() throws {
        var demuxer: TestDemuxer? = try sample.demuxer("test://static", tracks: [0])
        var packets = try [#require(try demuxer?.readPacket()), #require(try demuxer?.readPacket())]
        #expect(sample.host.liveReferences == 1)
        demuxer = nil
        #expect(sample.host.liveReferences == 1)
        packets.removeAll()
        #expect(sample.host.liveReferences == 0)
    }

    @Test func readErrorCarriesTheModulesMessage() throws {
        let demuxer = try sample.demuxer("test://broken")
        _ = try demuxer.readPacket()
        _ = try demuxer.readPacket()
        #expect(throws: ModuleError(.failed, "broken stream")) { try demuxer.readPacket() }
    }

    @Test func cancelFailsLaterReads() throws {
        let demuxer = try sample.demuxer()
        demuxer.cancel()
        #expect(throws: ModuleError(.failed, "cancelled")) { try demuxer.readPacket() }
    }

    @Test func opensFurtherURLsThroughFlow() throws {
        let sources = try #require(sample.host.mediaSource("source"))
        _ = try sample.host.demuxers[0].make(sample.open("test://opener")) { try sources.open($0) }
        #expect(sample.host.logs.contains(TestHost.LogEntry(.info, "opened")))
        #expect(sample.host.logs.contains(TestHost.LogEntry(.info, "open_failed")))
        #expect(sample.host.logs.contains(TestHost.LogEntry(.info, "open_failure cannot open test://fail")))
    }
}

@MainActor
struct VideoDecoderTests {
    let sample: ActivatedSample
    let format = VideoFormat(codec: "flowtest", size: PixelSize(width: 32, height: 16))

    init() throws {
        sample = try ActivatedSample()
    }

    private func make(_ format: VideoFormat? = nil) throws -> TestVideoDecoder {
        try sample.host.videoDecoders[0].make(VideoDecoderConfiguration(format: format ?? self.format, accepting: [.nv12, .p010], heldFrames: 6))
    }

    @Test func supportCarriesTheModulesReason() {
        let factory = sample.host.videoDecoders[0]
        #expect(factory.support(for: format, accepting: [.nv12]) == .software)
        #expect(factory.support(for: format, accepting: [.p010]) == .none(reason: "NV12 is not accepted"))
        var other = format
        other.codec = "h264"
        #expect(factory.support(for: other, accepting: [.nv12]) == .none(reason: "only flowtest"))
    }

    @Test func makeNegotiatesTheConfiguration() throws {
        let decoder = try make()
        #expect(decoder.outputFormat == .nv12)
        #expect(decoder.outputIsNative)
        #expect(decoder.outputDelay == 1)
        #expect(decoder.framesInFlight == 0)
        #expect(sample.host.logs.last == TestHost.LogEntry(.info, "held_frames 6"))
        _ = try sample.host.videoDecoders[0].make(VideoDecoderConfiguration(format: format, accepting: [.nv12], heldFrames: 2, background: true))
        #expect(sample.host.logs.suffix(2) == [TestHost.LogEntry(.info, "held_frames 2"), TestHost.LogEntry(.info, "background")])
        #expect(throws: ModuleError(.failed, "NV12 is not accepted")) {
            try sample.host.videoDecoders[0].make(VideoDecoderConfiguration(format: format, accepting: [.p010], heldFrames: 2))
        }
    }

    @Test func refusesAnOutputFormatNotAccepted() {
        var bad = format
        bad.codec = "flowtest-bad"
        #expect(throws: ModuleError(.failed, "output format \(kCVPixelFormatType_32BGRA) is not accepted")) {
            try sample.host.videoDecoders[0].make(VideoDecoderConfiguration(format: bad, accepting: [.nv12], heldFrames: 2))
        }
    }

    @Test func pushesFramesAndHoldsThePacketMeanwhile() throws {
        let decoder = try make()
        let demuxer = try sample.demuxer(tracks: [0])
        try decoder.decode(#require(try demuxer.readPacket()))
        // The decoder holds the frame back, and with it a count on the packet's owner.
        #expect(decoder.frames.isEmpty)
        #expect(sample.host.liveReferences == 1)
        try decoder.decode(#require(try demuxer.readPacket()))
        #expect(decoder.frames.count == 1)
        #expect(sample.host.liveReferences == 1)
        try decoder.drain()
        #expect(sample.host.liveReferences == 0)

        let frames = decoder.frames
        #expect(frames.map(\.pts) == [MediaTime(value: 0, timescale: 25), MediaTime(value: 1, timescale: 25)])
        #expect(frames.allSatisfy { CVPixelBufferGetIOSurface($0.pixelBuffer) != nil })
        #expect(frames.first?.color == ColorInfo(primaries: 9, transfer: 16, matrix: 9, range: .full, chromaLocation: 2))
        #expect(frames.first?.geometry == FrameGeometry(rotation: 90, mirrored: true, pixelAspectRatio: Rational(4, 3)))
        #expect(frames.first?.duration == MediaTime(value: 1, timescale: 25))
        #expect(frames.map { firstByte(of: $0.pixelBuffer) } == [0, 1])
        #expect(decoder.rejectedFrames.isEmpty)
    }

    @Test func copiesTheGeneration() throws {
        let decoder = try make()
        try decoder.decode(TestPacket(bytes: [1], pts: .zero, generation: 3))
        try decoder.drain()
        #expect(decoder.frames.map(\.generation) == [3])
    }

    @Test func errorsKeepTheirCode() throws {
        let decoder = try make()
        #expect(throws: ModuleError(.resetRequired, "lost the session")) { try decoder.decode(TestPacket(bytes: Array("R".utf8))) }
        #expect(throws: ModuleError(.failed, "corrupt packet")) { try decoder.decode(TestPacket(bytes: Array("E".utf8))) }
    }

    @Test func flushDropsTheHeldFrame() throws {
        let decoder = try make()
        try decoder.decode(TestPacket(bytes: [1], pts: .zero))
        decoder.flush()
        try decoder.drain()
        #expect(decoder.frames.isEmpty)
    }
}

@MainActor
struct AudioDecoderTests {
    let sample: ActivatedSample
    let format = AudioFormat(codec: "flowtest-pcm", sampleRate: 48_000, channelCount: 2)

    init() throws {
        sample = try ActivatedSample()
    }

    @Test func supportCarriesTheModulesReason() {
        #expect(sample.host.audioDecoders[0].support(for: format) == .software)
        #expect(sample.host.audioDecoders[0].support(for: AudioFormat(codec: "aac", sampleRate: 48_000, channelCount: 2)) == .none(reason: "only flowtest-pcm"))
    }

    @Test func writesPCMInTheOutputFormat() throws {
        let decoder = try sample.host.audioDecoders[0].make(format, output: PCMFormat(sampleRate: 48_000, channelCount: 3))
        try decoder.decode(TestPacket(bytes: [255], pts: MediaTime(value: 1, timescale: 25), trim: SampleTrim(start: 2)))
        try decoder.drain()
        #expect(decoder.writes == [
            PCMWrite(samples: [Float](repeating: 1, count: 6), pts: MediaTime(value: 1, timescale: 25)),
            PCMWrite(samples: [0, 0, 0], pts: nil),
        ])
    }

    @Test func failuresCarryTheModulesMessage() throws {
        #expect(throws: ModuleError(.failed, "1 to 8 channels")) {
            try sample.host.audioDecoders[0].make(format, output: PCMFormat(sampleRate: 48_000, channelCount: 9))
        }
        let decoder = try sample.host.audioDecoders[0].make(format, output: PCMFormat(sampleRate: 48_000, channelCount: 2))
        #expect(throws: ModuleError(.failed, "corrupt packet")) { try decoder.decode(TestPacket(bytes: Array("E".utf8))) }
    }

    @Test func passthroughFormat() {
        let factory = sample.host.audioDecoders[0]
        #expect(factory.passthroughFormat(for: AudioFormat(codec: "eac3", sampleRate: 48_000, channelCount: 6))
            == PCMFormat(sampleRate: 192_000, channelCount: 2, passthrough: "eac3"))
        #expect(factory.passthroughFormat(for: format) == nil)
    }
}

@MainActor
struct SubtitleDecoderTests {
    let sample: ActivatedSample

    init() throws {
        sample = try ActivatedSample()
    }

    @Test func supportCarriesTheModulesReason() {
        let factory = sample.host.subtitleDecoders[0]
        #expect(factory.support(for: SubtitleFormat(codec: "flowtest-ass")) == .software)
        #expect(factory.support(for: SubtitleFormat(codec: "ass")) == .none(reason: "only flowtest-ass and flowtest-bitmap"))
    }

    @Test func decodesASSEvents() throws {
        let decoder = try sample.host.subtitleDecoders[0].make(SubtitleFormat(codec: "flowtest-ass"))
        #expect(decoder.kind == .ass)
        #expect(decoder.assHeader == "[Script Info]\nScriptType: v4.00+\n")
        let events = try decoder.decode(TestPacket(bytes: [0], pts: .zero, duration: MediaTime(value: 1, timescale: 25)))
        #expect(events == [.ass(ASSEvent(pts: .zero, duration: MediaTime(value: 1, timescale: 25), line: "0,0,Default,,0,0,0,,Synthetic"))])
        #expect(throws: ModuleError(.failed, "corrupt packet")) { try decoder.decode(TestPacket(bytes: Array("E".utf8))) }
    }

    @Test func decodesBitmapEvents() throws {
        let decoder = try sample.host.subtitleDecoders[0].make(SubtitleFormat(codec: "flowtest-bitmap"))
        #expect(decoder.kind == .bitmap)
        #expect(decoder.assHeader == nil)
        let events = try decoder.decode(TestPacket(bytes: [0], pts: .zero))
        let pixels: [UInt8] = [255, 255, 255, 255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255, 255]
        let rect = BitmapRect(frame: PixelRect(x: 10, y: 20, width: 2, height: 2), stride: 8, pixels: pixels)
        #expect(events == [.bitmap(BitmapEvent(pts: .zero, duration: nil, canvasSize: PixelSize(width: 640, height: 480), rects: [rect]))])
    }
}
