@testable import FlowExternal
import FlowMedia
import FlowModuleABI
import FlowModuleAPI
import FlowTestSupport
import Foundation
import Testing

/// The synthetic module, activated.
@MainActor
struct ActivatedModule {
    let fixture: TestModule
    let registrar = RecordingComponentRegistrar()

    init() async throws {
        fixture = try await TestModule()
        try NativeModule(bundle: fixture.bundle).activate(registrar.context)
    }

    // swiftlint:disable force_unwrapping - The module registered one of each.
    var sources: any MediaSourceFactory { registrar.mediaSources.first! }
    var demuxers: any DemuxerFactory { registrar.demuxers.first! }
    var videoDecoders: any VideoDecoderFactory { registrar.videoDecoders.first! }
    var audioDecoders: any AudioDecoderFactory { registrar.audioDecoders.first! }
    var subtitleDecoders: any SubtitleDecoderFactory { registrar.subtitleDecoders.first! }
    // swiftlint:enable force_unwrapping

    func open(_ url: String) throws -> any MediaSource {
        // swiftlint:disable:next force_unwrapping - Test URLs are valid.
        try sources.open(URL(string: url)!)
    }
}

/// Opens through the module's own media source factory, as the core's opener would.
struct FactoryOpener: MediaOpener {
    let factory: any MediaSourceFactory

    func open(_ url: URL) throws -> any MediaSource {
        try factory.open(url)
    }
}

@MainActor
struct NativeMediaSourceTests {
    let module: ActivatedModule

    init() async throws {
        module = try await ActivatedModule()
    }

    @Test func readsTheModulesBytes() throws {
        let source = try module.open("test://media")
        #expect(source.url.absoluteString == "test://media")
        #expect(source.isSeekable)
        #expect(source.length == 9)
        var bytes = [UInt8](repeating: 0, count: 16)
        let count = try bytes.withUnsafeMutableBytes { try source.read(into: $0, at: 4) }
        #expect(count == 5)
        #expect(Array(bytes[0..<5]) == Array("TEST".utf8) + [4])
        #expect(try bytes.withUnsafeMutableBytes { try source.read(into: $0, at: 9) } == 0)
    }

    @Test func cancelFailsLaterReads() throws {
        let source = try module.open("test://media")
        source.cancel()
        #expect(module.fixture.counter("source_cancel") == 1)
        var bytes = [UInt8](repeating: 0, count: 4)
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_FAILED, message: "cancelled")) {
            try bytes.withUnsafeMutableBytes { try source.read(into: $0, at: 0) }
        }
    }

    @Test func openFailureCarriesTheModulesMessage() {
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_FAILED, message: "cannot open test://fail")) {
            try module.open("test://fail")
        }
        #expect(module.fixture.counter("source_destroy") == 0)
    }

    @Test func destroyedWhenReleased() throws {
        _ = try module.open("test://media")
        #expect(module.fixture.counter("source_destroy") == 1)
    }
}

@MainActor
struct NativeDemuxerTests {
    let module: ActivatedModule

    init() async throws {
        module = try await ActivatedModule()
    }

    private func make(_ url: String = "test://media") throws -> any Demuxer {
        try module.demuxers.make(module.open(url), opener: NoMediaOpener())
    }

    private func readAll(_ demuxer: any Demuxer) throws -> [Packet] {
        var packets: [Packet] = []
        while let packet = try demuxer.readPacket() {
            packets.append(packet)
        }
        return packets
    }

    @Test func probesThroughFlowsSource() throws {
        #expect(try module.demuxers.probe(module.open("test://media")) == .certain)
        #expect(try module.demuxers.probe(module.open("test://other")) == .unsupported)
    }

    @Test func makeFailureCarriesTheModulesMessage() {
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_FAILED, message: "not synthetic media")) { try make("test://other") }
    }

    @Test func tracksAreConverted() throws {
        let demuxer = try make()
        #expect(demuxer.tracks.count == 3)
        let video = VideoFormat(
            codec: CodecID("flowtest"), codecTag: 0x6674_7374, profile: 1, level: nil, bitDepth: 8, chromaFormat: .yuv420,
            chromaBitDepth: 8, size: PixelSize(width: 64, height: 48),
            color: ColorInfo(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL, range: .full, chromaLocation: .topLeft),
            hdr: HDRMetadata(
                displayPrimaries: [SIMD2(0.708, 0.292), SIMD2(0.170, 0.797), SIMD2(0.131, 0.046), SIMD2(0.3127, 0.3290)],
                displayLuminance: 0.005...1000, maxCLL: 1000, maxFALL: 400
            ),
            geometry: FrameGeometry(rotation: .clockwise90, mirrored: true, pixelAspectRatio: PixelAspectRatio(4, 3)),
            frameRate: FrameRate(25), reorderDepth: 1, extradata: [1, 2, 3, 4]
        )
        #expect(demuxer.tracks[0] == Track(
            index: 0, format: .video(video), duration: MediaTime(value: 1, timescale: 1), isDefault: true, language: "en",
            title: "Synthetic"
        ))
        #expect(demuxer.tracks[1].format == .audio(AudioFormat(
            codec: CodecID("flowtest-pcm"), sampleRate: 48_000, channelLayout: .stereo, blockAlign: 8, extradata: [1, 2, 3, 4]
        )))
        #expect(demuxer.tracks[2].format == .subtitle(SubtitleFormat(
            codec: CodecID("flowtest-ass"), extradata: Array("[Script Info]\nScriptType: v4.00+\n".utf8), size: PixelSize(width: 640, height: 480)
        )))
        #expect(demuxer.attachments.map(\.name) == ["font.ttf"])
        #expect(demuxer.attachments.first?.mimeType == "font/ttf")
        #expect(demuxer.attachments.first?.data == Data("ttf".utf8))
    }

    /// A module built against a header whose FlowAudioFormat ends before block_align: Flow reads that and what follows as
    /// unset.
    @Test func readsAShorterFormatAsFarAsWritten() throws {
        #expect(try make("test://short-audio").tracks[1].format == .audio(AudioFormat(
            codec: CodecID("flowtest-pcm"), sampleRate: 48_000, channelLayout: .stereo
        )))
    }

    @Test func readsPacketsOfEnabledTracks() throws {
        let demuxer = try make()
        demuxer.setEnabledTracks([0, 1, 2])
        let packets = try readAll(demuxer)
        #expect(packets.map(\.trackIndex) == Array(repeating: [0, 1, 2], count: 4).flatMap(\.self))
        let audio = packets[1]
        #expect(audio.pts == MediaTime(value: 0, timescale: 25))
        #expect(audio.duration == MediaTime(value: 1, timescale: 25))
        #expect(audio.trim == SampleTrim(start: 2))
        #expect(audio.padding == 8)
        #expect(audio.isKeyframe)
        #expect(Array(audio.bytes) == [0, 1, 0, 0])

        demuxer.setEnabledTracks([0])
        try demuxer.seek(to: .zero, mode: .keyframe)
        #expect(try readAll(demuxer).map(\.pts) == (0..<4).map { MediaTime(value: $0, timescale: 25) })
    }

    @Test func packetBytesLiveAsLongAsTheirOwner() throws {
        let demuxer = try make()
        demuxer.setEnabledTracks([0])
        var packets = try readAll(demuxer)
        #expect(module.fixture.counter("packet_release") == 0)
        packets.removeFirst()
        #expect(module.fixture.counter("packet_release") == 1)
        packets.removeAll()
        #expect(module.fixture.counter("packet_release") == 4)
    }

    /// test://static's packets share one reference, released once the demuxer and every packet let go.
    @Test func staticPacketsShareTheirOwner() throws {
        var demuxer: (any Demuxer)? = try make("test://static")
        demuxer?.setEnabledTracks([0])
        var packets = try [demuxer?.readPacket(), demuxer?.readPacket()]
        demuxer = nil
        #expect(module.fixture.counter("packet_release") == 0)
        packets.removeAll()
        #expect(module.fixture.counter("packet_release") == 1)
        #expect(module.fixture.counter("demuxer_destroy") == 1)
    }

    @Test func seeks() throws {
        let demuxer = try make()
        demuxer.setEnabledTracks([0])
        try demuxer.seek(to: MediaTime(value: 80, timescale: 1000), mode: .exact)
        #expect(try demuxer.readPacket()?.pts == MediaTime(value: 2, timescale: 25))
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_FAILED, message: "seek past the end")) {
            try demuxer.seek(to: MediaTime(value: 1, timescale: 1), mode: .keyframe)
        }
    }

    @Test func readErrorCarriesTheModulesMessage() throws {
        let demuxer = try make("test://broken")
        demuxer.setEnabledTracks([0, 1])
        _ = try demuxer.readPacket()
        _ = try demuxer.readPacket()
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_FAILED, message: "broken stream")) { try demuxer.readPacket() }
    }

    @Test func cancelFailsLaterReads() throws {
        let demuxer = try make()
        demuxer.setEnabledTracks([0])
        demuxer.cancel()
        #expect(module.fixture.counter("demuxer_cancel") == 1)
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_FAILED, message: "cancelled")) { try demuxer.readPacket() }
    }

    @Test func destroyedWithItsSourceWhenReleased() throws {
        _ = try make()
        #expect(module.fixture.counter("demuxer_destroy") == 1)
        #expect(module.fixture.counter("source_destroy") == 1)
    }

    /// The demuxer opens test://media and test://fail through Flow's opener, which here is the module's own factory.
    @Test func opensFurtherURLsThroughFlow() throws {
        _ = try module.demuxers.make(module.open("test://opener"), opener: FactoryOpener(factory: module.sources))
        #expect(module.fixture.counter("opened") == 1)
        #expect(module.fixture.counter("open_failed") == 1)
        #expect(module.fixture.text("open_failure") == "cannot open test://fail (failed)")
        // test://media through the opener, then test://opener with the demuxer.
        #expect(module.fixture.counter("source_destroy") == 2)
    }

    @Test func refusesASourceTooSmallToHoldDestroy() throws {
        _ = try module.demuxers.make(module.open("test://small-source"), opener: FactoryOpener(factory: module.sources))
        #expect(module.fixture.counter("open_too_small_refused") == 1)
        #expect(module.fixture.counter("source_destroy") == 1, "Nothing opened")
    }
}
