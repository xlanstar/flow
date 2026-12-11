@testable import FlowExternal
@_spi(Benchmark) @testable import FlowMetal
@testable import FlowModuleConformance
import CoreVideo
import FlowMedia
import FlowModuleABI
import FlowModuleAPI
import FlowModuleFormat
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import Metal
import Testing

/// An SDK's example of SDK/conformance/SPEC.md.
enum SDKExample: String, CaseIterable, CustomTestStringConvertible {
    /// SDKModule.swift.
    case swift
    /// SDK/rust/example.
    case rust

    /// Rust's needs cargo in PATH.
    static var available: [Self] { cargoInstalled ? allCases : [.swift] }

    var testDescription: String { rawValue }

    /// The id its components' ids start with.
    var moduleID: String {
        switch self {
        case .swift: "com.example.sdk"
        case .rust: "com.example.rust"
        }
    }

    func fixture() async throws -> TestModule {
        switch self {
        case .swift: try await TestModule.sdk()
        case .rust: try await TestModule.rust()
        }
    }
}

/// An SDK's example (SDKModule.swift by default), activated through the loader as an installed module is.
@MainActor
struct ActivatedSDKModule {
    let example: SDKExample
    let fixture: TestModule
    let registrar = RecordingComponentRegistrar()

    init(_ example: SDKExample = .swift) async throws {
        self.example = example
        fixture = try await example.fixture()
        try NativeModule(bundle: fixture.bundle).activate(registrar.context)
    }

    func node(_ name: String) throws -> any Metal4ShaderNode {
        try #require(registrar.node("\(example.moduleID).\(name)") as? any Metal4ShaderNode)
    }

    // swiftlint:disable:next force_unwrapping - The module registered one of each.
    var sources: any MediaSourceFactory { registrar.mediaSources.first! }
    // swiftlint:disable:next force_unwrapping - The module registered one of each.
    var demuxers: any DemuxerFactory { registrar.demuxers.first! }
    // swiftlint:disable:next force_unwrapping - The module registered one of each.
    var videoDecoders: any VideoDecoderFactory { registrar.videoDecoders.first! }
    // swiftlint:disable:next force_unwrapping - The module registered one of each.
    var audioDecoders: any AudioDecoderFactory { registrar.audioDecoders.first! }
    // swiftlint:disable:next force_unwrapping - The module registered one of each.
    var subtitleDecoders: any SubtitleDecoderFactory { registrar.subtitleDecoders.first! }

    func open(_ url: String) throws -> any MediaSource {
        // swiftlint:disable:next force_unwrapping - Test URLs are valid.
        try sources.open(URL(string: url)!)
    }

    func demuxer(_ url: String = "test://media", tracks: Set<Int> = [0, 1, 2]) throws -> any Demuxer {
        let demuxer = try demuxers.make(open(url), opener: NoMediaOpener())
        demuxer.setEnabledTracks(tracks)
        return demuxer
    }
}

/// Negotiation and registration of a module written with FlowModuleSDK.
@MainActor
struct SDKModuleTests {
    @Test func registersEveryComponent() async throws {
        let module = try await ActivatedSDKModule()
        let registrar = module.registrar
        #expect(registrar.mediaSources.map(\.id) == ["com.example.sdk.source"])
        #expect(registrar.mediaSources.first?.schemes == ["test", "test2"])
        #expect(registrar.demuxers.map(\.id) == ["com.example.sdk.demuxer"])
        #expect(registrar.videoDecoders.map(\.id) == ["com.example.sdk.video"])
        #expect(registrar.audioDecoders.map(\.id) == ["com.example.sdk.audio"])
        #expect(registrar.subtitleDecoders.map(\.id) == ["com.example.sdk.subtitle"])
        #expect(registrar.renderNodes.map(\.descriptor.id) == ["invert", "probe", "broken"].map { "com.example.sdk.\($0)" })
        for kind in ["source", "demuxer", "video", "audio", "subtitle", "strength", "invert", "probe", "broken"] {
            #expect(module.fixture.counter("register_\(kind)") == Int64(FLOW_OK), "\(kind)")
        }
        #expect(module.fixture.counter("entry") == 1)
        #expect(module.fixture.counter("host_capabilities") == Int64(NativeHost.capabilities.count))
    }

    /// Two Swift modules, each with FlowModuleSDK aliased after its id as `flow-module init` writes it, activate in one
    /// process without a class of the same name: the ObjC runtime has none to warn is implemented in both.
    @Test func swiftModulesShareNoClassName() async throws {
        let sdk = try await ActivatedSDKModule()
        let template = try await TestModule.swiftTemplate(manifest: ["id": "com.example.mymodule", "name": "MyModule", "version": "0.1.0", "abi": 0])
        try NativeModule(bundle: template.bundle).activate(RecordingComponentRegistrar().context)
        #expect(sdk.registrar.mediaSources.count == 1)
        let sdkClasses = sdk.fixture.classNames
        let templateClasses = template.classNames
        #expect(sdkClasses.contains { $0.hasPrefix("_TtC29FlowModuleSDK_com_example_sdk") })
        #expect(templateClasses.contains { $0.hasPrefix("_TtC34FlowModuleSDK_com_example_mymodule") })
        #expect(sdkClasses.isDisjoint(with: templateClasses), "\(sdkClasses.intersection(templateClasses).sorted())")
        #expect(!sdkClasses.union(templateClasses).contains { $0.hasPrefix("_TtC13FlowModuleSDK") })
    }

    /// A module built with a later header, whose FlowHost grew and took the next tag, loads beside Flow and a module of
    /// Flow's header: each image's generic code sees its own FlowHost size and copies no byte past it. Swift shares an
    /// imported struct's type metadata in the process by its tag, and Flow's came first.
    @Test func modulesOfAnotherHeaderRevisionKeepTheirFlowHostSize() async throws {
        #expect(genericSize(FlowHost.self) == MemoryLayout<FlowHost>.size)
        let sdk = try await ActivatedSDKModule()
        let revised = try await TestModule.revisedHostTemplate()
        try NativeModule(bundle: revised.bundle).activate(RecordingComponentRegistrar().context)
        #expect(sdk.fixture.hostSize(generic: false) == MemoryLayout<FlowHost>.size)
        #expect(revised.hostSize(generic: false) == MemoryLayout<FlowHost>.size + TestModule.revisedHostGrowth)
        for module in [sdk.fixture, revised] {
            #expect(module.hostSize(generic: true) == module.hostSize(generic: false))
            #expect(module.hostCopyKeepsTheNextBytes)
        }
        #expect(genericSize(FlowHost.self) == MemoryLayout<FlowHost>.size)
    }

    @Test func refusesIDsOutsideTheModulesID() async throws {
        let fixture = try await TestModule.sdk(manifest: TestModule.sdkManifest.merging(["id": "com.example.other"]) { $1 })
        let registrar = RecordingComponentRegistrar()
        try NativeModule(bundle: fixture.bundle).activate(registrar.context)
        #expect(fixture.text("module_id") == "com.example.other")
        for kind in ["source", "demuxer", "video", "audio", "subtitle", "strength", "invert", "probe", "broken"] {
            #expect(fixture.counter("register_\(kind)") == Int64(FLOW_ERROR_FAILED), "\(kind)")
        }
        #expect(fixture
            .text("register_failure") == #"component id "com.example.sdk.broken" must start with "com.example.other." (the manifest's id and a dot)"#)
        #expect(registrar.mediaSources.isEmpty && registrar.subtitleDecoders.isEmpty && registrar.renderNodes.isEmpty)
        #expect(registrar.vocabulary.properties.isEmpty)
    }

    @Test func registersOnlyCapabilitiesFlowHas() async throws {
        let fixture = try await TestModule.sdk()
        let registrar = RecordingComponentRegistrar()
        let capabilities = NativeHost.capabilities.subtracting([FLOW_CAP_AUDIO_DECODER])
        try NativeModule(bundle: fixture.bundle, capabilities: capabilities).activate(registrar.context)
        #expect(fixture.counter("host_capabilities") == Int64(capabilities.count))
        #expect(fixture.counter("register_audio") == Int64(FLOW_ERROR_INCOMPATIBLE))
        #expect(fixture.counter("factory_destroy") == 1, "The module keeps and releases a factory Flow refused")
        #expect(registrar.audioDecoders.isEmpty)
        #expect(registrar.videoDecoders.count == 1)
    }

    @Test func entryFailureCarriesTheModulesError() async throws {
        let fixture = try await TestModule.sdk()
        let module = NativeModule(bundle: fixture.bundle, capabilities: NativeHost.capabilities.subtracting([FLOW_CAP_MEDIA_DEMUXER]))
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_INCOMPATIBLE, message: "Flow lacks media.demuxer")) {
            try module.activate(RecordingComponentRegistrar().context)
        }
        #expect(fixture.counter("activate") == 0)
        #expect(fixture.counter("host_capabilities") == Int64(NativeHost.capabilities.count - 1))
        #expect(fixture.text("module_id") == "com.example.sdk")
    }

    @Test func registryIsRevokedAfterDeactivate() async throws {
        let fixture = try await TestModule.sdk()
        let registrar = RecordingComponentRegistrar()
        let module = NativeModule(bundle: fixture.bundle)
        try module.activate(registrar.context)
        #expect(fixture.registerAgain() == FLOW_OK)
        #expect(fixture.registerNodeAgain() == FLOW_OK)
        #expect(registrar.demuxers.map(\.id) == ["com.example.sdk.demuxer", "com.example.sdk.late"])
        #expect(registrar.renderNodes.last?.descriptor.id == "com.example.sdk.late")
        module.deactivate()
        #expect(fixture.counter("deactivate") == 1)
        #expect(fixture.registerAgain() == FLOW_ERROR_REVOKED)
        #expect(fixture.registerNodeAgain() == FLOW_ERROR_REVOKED)
    }

    @Test func storageAndLogComeFromFlow() async throws {
        let start = Date()
        let module = try await ActivatedSDKModule()
        #expect(module.fixture.text("storage") == module.registrar.storage.url.path(percentEncoded: false))
        #expect(try await flowLogMessages(category: "com.example.sdk", since: start).contains("synthetic module activated"))
    }

    /// The module's `deinit` runs from FlowModule.destroy, once it is retired and nothing made from it is in use.
    @Test(.timeLimit(.minutes(1))) func retiredModuleIsReleasedOnceNothingIsInUse() async throws {
        let fixture = try await TestModule.sdk()
        let module = NativeModule(bundle: fixture.bundle)
        var registrar: RecordingComponentRegistrar? = RecordingComponentRegistrar()
        try module.activate(#require(registrar).context)
        let url = try #require(URL(string: "test://media"))
        var demuxer: (any Demuxer)? = try registrar?.demuxers.first?.make(#require(registrar?.mediaSources.first).open(url), opener: NoMediaOpener())
        demuxer?.setEnabledTracks([0])
        var packet = try demuxer?.readPacket()
        #expect(packet?.owner != nil)
        module.deactivate()
        LoadedImage.retire(fixture.bundle)
        registrar = nil
        demuxer = nil
        #expect(fixture.counter("factory_destroy") == 5)
        // Nodes go on the main run loop.
        while fixture.counter("node_destroy") < 3 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(fixture.counter("module_destroy") == 0, "The packet holds its reference")
        packet = nil
        #expect(fixture.counter("packet_release") == 1)
        #expect(fixture.counter("module_destroy") == 1)
        #expect(fixture.counter("node_destroy_off_main") == 0)
        #expect(fixture.counter("used_after_destroy") == 0)
    }
}

@MainActor
struct SDKMediaTests {
    let module: ActivatedSDKModule

    init() async throws {
        module = try await ActivatedSDKModule()
    }

    private func readAll(_ demuxer: any Demuxer) throws -> [Packet] {
        var packets: [Packet] = []
        while let packet = try demuxer.readPacket() {
            packets.append(packet)
        }
        return packets
    }

    @Test func sourceReadsTheModulesBytes() throws {
        let source = try module.open("test://media")
        #expect(source.url.absoluteString == "test://media")
        #expect(source.isSeekable)
        #expect(source.length == 9)
        var bytes = [UInt8](repeating: 0, count: 16)
        #expect(try bytes.withUnsafeMutableBytes { try source.read(into: $0, at: 4) } == 5)
        #expect(Array(bytes[0..<5]) == Array("TEST".utf8) + [4])
        source.cancel()
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_FAILED, message: "cancelled")) {
            try bytes.withUnsafeMutableBytes { try source.read(into: $0, at: 0) }
        }
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_FAILED, message: "cannot open test://fail")) { try module.open("test://fail") }
    }

    @Test func demuxerProbesThroughFlowsSource() throws {
        #expect(try module.demuxers.probe(module.open("test://media")) == .certain)
        #expect(try module.demuxers.probe(module.open("test://other")) == .unsupported)
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_FAILED, message: "not synthetic media")) {
            try module.demuxers.make(module.open("test://other"), opener: NoMediaOpener())
        }
    }

    /// Flow's adapter reads what the SDK wrote: every field of every track.
    @Test func tracksAreConverted() throws {
        let demuxer = try module.demuxer()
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
            index: 0, format: .video(video), duration: MediaTime(value: 1, timescale: 1), isDefault: true, language: "en", title: "Synthetic"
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

    @Test func demuxerReadsAndSeeks() throws {
        let demuxer = try module.demuxer()
        do {
            let packets = try readAll(demuxer)
            #expect(packets.map(\.trackIndex) == Array(repeating: [0, 1, 2], count: 4).flatMap(\.self))
            #expect(packets[1].pts == MediaTime(value: 0, timescale: 25))
            #expect(packets[1].trim == SampleTrim(start: 2))
            #expect(packets[1].padding == 8)
            #expect(Array(packets[1].bytes) == [0, 1, 0, 0])
            #expect(module.fixture.counter("packet_release") == 0)
        }
        #expect(module.fixture.counter("packet_release") == 12)

        demuxer.setEnabledTracks([0])
        try demuxer.seek(to: MediaTime(value: 80, timescale: 1000), mode: .exact)
        #expect(try readAll(demuxer).map(\.pts) == (2..<4).map { MediaTime(value: $0, timescale: 25) })
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_FAILED, message: "seek past the end")) {
            try demuxer.seek(to: MediaTime(value: 1, timescale: 1), mode: .keyframe)
        }
    }

    /// test://static's packets share one reference, released once the demuxer and every packet let go.
    @Test func staticPacketsShareTheirOwner() throws {
        var demuxer: (any Demuxer)? = try module.demuxer("test://static", tracks: [0])
        var packets = try [demuxer?.readPacket(), demuxer?.readPacket()]
        demuxer = nil
        #expect(module.fixture.counter("packet_release") == 0)
        packets.removeAll()
        #expect(module.fixture.counter("packet_release") == 1)
        #expect(module.fixture.counter("demuxer_destroy") == 1)
    }

    @Test func demuxerErrorsCarryTheModulesMessage() throws {
        let broken = try module.demuxer("test://broken", tracks: [0, 1])
        _ = try broken.readPacket()
        _ = try broken.readPacket()
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_FAILED, message: "broken stream")) { try broken.readPacket() }

        let cancelled = try module.demuxer()
        cancelled.cancel()
        #expect(module.fixture.counter("demuxer_cancel") == 1)
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_FAILED, message: "cancelled")) { try cancelled.readPacket() }
    }

    @Test func demuxerOpensFurtherURLsThroughFlow() throws {
        _ = try module.demuxers.make(module.open("test://opener"), opener: FactoryOpener(factory: module.sources))
        #expect(module.fixture.counter("opened") == 1)
        #expect(module.fixture.counter("open_failed") == 1)
        #expect(module.fixture.text("open_failure") == "cannot open test://fail (failed)")
        #expect(module.fixture.counter("demuxer_destroy") == 1)
        // test://media through the opener, then test://opener with the demuxer.
        #expect(module.fixture.counter("source_destroy") == 2)
    }
}

@MainActor
struct SDKDecoderTests {
    let module: ActivatedSDKModule
    let format = VideoFormat(codec: CodecID("flowtest"), chromaFormat: .yuv420, chromaBitDepth: 8, size: PixelSize(width: 32, height: 16))

    init() async throws {
        module = try await ActivatedSDKModule()
    }

    private func makeVideo(_ format: VideoFormat? = nil, sink: RecordingFrameSink = RecordingFrameSink()) throws -> any VideoDecoder {
        try module.videoDecoders.make(format ?? self.format, accepting: [.nv12, .p010], heldFrames: 6, sink: sink)
    }

    @Test func videoSupportCarriesTheModulesReason() {
        #expect(module.videoDecoders.support(for: format, accepting: [.nv12]) == .software)
        #expect(module.videoDecoders.support(for: format, accepting: [.p010]) == .none(reason: "NV12 is not accepted"))
    }

    @Test func videoMakeNegotiatesTheConfiguration() throws {
        let decoder = try makeVideo()
        #expect(decoder.outputFormat == .nv12)
        #expect(decoder.outputIsNative)
        #expect(decoder.outputDelay == 1)
        #expect(decoder.framesInFlight == 0)
        #expect(module.fixture.counter("held_frames") == 6)
        _ = try module.videoDecoders.makeBackground(format, accepting: [.nv12], heldFrames: 2, sink: RecordingFrameSink())
        #expect(module.fixture.counter("background") == 1)

        var bad = format
        bad.codec = CodecID("flowtest-bad")
        #expect(throws: NativeModuleError.invalid("output format \(kCVPixelFormatType_32BGRA) is not accepted")) {
            try module.videoDecoders.make(bad, accepting: [.nv12], heldFrames: 2, sink: RecordingFrameSink())
        }
    }

    @Test func videoPushesFramesAndHoldsThePacketMeanwhile() throws {
        let sink = RecordingFrameSink()
        let decoder = try makeVideo(sink: sink)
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
        #expect(frames.map(\.generation) == [2, 2])
        #expect(frames.first?.color == ColorInfo(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL, range: .full, chromaLocation: .topLeft))
        #expect(frames.first?.geometry == FrameGeometry(rotation: .clockwise90, mirrored: true, pixelAspectRatio: PixelAspectRatio(4, 3)))
        #expect(frames.allSatisfy { CVPixelBufferGetIOSurface($0.pixelBuffer) != nil })
        let buffer = try #require(frames.first?.pixelBuffer)
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        #expect(CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.load(as: UInt8.self) == 7)
        CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
    }

    @Test func videoErrorsKeepTheirMeaning() throws {
        let decoder = try makeVideo()
        #expect(throws: VideoDecoderError.resetRequired) { try decoder.decode(PacketBytes(Array("R".utf8)).packet()) }
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_FAILED, message: "corrupt packet")) {
            try decoder.decode(PacketBytes(Array("E".utf8)).packet())
        }
    }

    @Test func audioWritesPCM() throws {
        let format = AudioFormat(codec: CodecID("flowtest-pcm"), sampleRate: 48_000, channelLayout: .stereo)
        #expect(module.audioDecoders.support(for: format) == .software)
        let sink = RecordingPCMSink()
        let decoder = try module.audioDecoders.make(format, output: PCMFormat(sampleRate: 48_000, channelCount: 2), sink: sink)
        try decoder.decode(PacketBytes([255]).packet(index: 1, trimStart: 1))
        try decoder.drain()
        #expect(sink.writes.map(\.samples) == [[Float](repeating: 1, count: 6), [0, 0]])
        #expect(sink.writes.map(\.pts) == [MediaTime(value: 1, timescale: 25), nil])
        #expect(module.audioDecoders.passthroughFormat(for: AudioFormat(codec: .eac3, sampleRate: 48_000, channelLayout: .stereo))
            == PCMFormat(sampleRate: 192_000, channelCount: 2, passthrough: .eac3))
        #expect(module.audioDecoders.passthroughFormat(for: format) == nil)
    }

    @Test func subtitlesDecodeEvents() throws {
        let ass = try module.subtitleDecoders.make(SubtitleFormat(codec: CodecID("flowtest-ass")))
        #expect(ass.kind == .ass)
        #expect(ass.assHeader == "[Script Info]\nScriptType: v4.00+\n")
        var events: [SubtitleEvent] = []
        try ass.decode(PacketBytes([0]).packet(index: 2), into: &events)
        guard case .ass(let event) = events.first else {
            Issue.record("no ASS event")
            return
        }
        #expect(event.line == "0,0,Default,,0,0,0,,Synthetic")
        #expect(event.pts == MediaTime(value: 2, timescale: 25))

        let bitmap = try module.subtitleDecoders.make(SubtitleFormat(codec: CodecID("flowtest-bitmap")))
        #expect(bitmap.kind == .bitmap)
        events = []
        try bitmap.decode(PacketBytes([0]).packet(), into: &events)
        guard case .bitmap(let picture) = events.first else {
            Issue.record("no bitmap event")
            return
        }
        #expect(picture.canvasSize == PixelSize(width: 640, height: 480))
        #expect(picture.rects.map(\.frame) == [PixelRect(x: 10, y: 20, width: 2, height: 2)])
        #expect(picture.rects.first?.pixels.prefix(8) == [255, 255, 255, 255, 0, 0, 0, 255])
    }
}

/// The SDKs' example nodes (SDKNodes.swift's, SDK/rust/example's) through their bridges and `NativeMetal4ShaderNode`.
@MainActor
struct SDKDisplayNodeTests {
    @Test(arguments: SDKExample.available) func flowReadsTheDescriptors(_ example: SDKExample) async throws {
        let module = try await ActivatedSDKModule(example)
        let id = example.moduleID
        #expect(try module.node("invert").descriptor == NodeDescriptor(id: "\(id).invert", placement: .display(.main), isPointwise: true))
        #expect(try module.node("broken").descriptor == NodeDescriptor(id: "\(id).broken", placement: .display(.main)))
        #expect(try module.node("probe").descriptor == NodeDescriptor(
            id: "\(id).probe", placement: .display(.scaled), readsInput: false, colorSpace: .linearRGB, qualityLevels: 2,
            properties: ["com.example.strength"], bindings: [.main, DisplayTextureName("NATIVE")], savedTexture: DisplayTextureName("PROBE")
        ))
    }

    @Test(arguments: SDKExample.available) func configureReadsFlowsSpecAndContext(_ example: SDKExample) async throws {
        let module = try await ActivatedSDKModule(example)
        let input = NodeSpec(
            texture: TextureSpec(size: PixelSize(width: 640, height: 360), pixelFormat: .bgr10a2Unorm),
            transform: TextureTransform(offset: SIMD2(0, 0.125))
        )
        let main = NodeSpec(
            texture: TextureSpec(size: PixelSize(width: 320, height: 180), pixelFormat: .rgb10a2Unorm),
            transform: TextureTransform(offset: SIMD2(0.5, -0.25))
        )
        // Every kind of value, as Flow encodes it; configure gets them all, the scheduler's filter aside.
        let context = NodeContext(
            hook: .scaled,
            scaledSize: PixelSize(width: 1280, height: 720),
            properties: [
                "com.example.strength": .int(40), "double": .double(0.5), "whole": .double(2), "bool": .bool(true),
                "string": .string("s"), "null": .null, "time": .time(MediaTime(value: 3, timescale: 2)),
                "size": .size(PixelSize(width: 7, height: 9)), "array": .array([.int(1), .string("a")]),
            ],
            sourcePeak: 1000,
            targetPeak: 203.5,
            bindings: [.main: main]
        )
        #expect(try module.node("probe").configure(input: input, context: context) == NodeTextures(
            output: NodeSpec(
                texture: TextureSpec(size: PixelSize(width: 1280, height: 360), pixelFormat: .rgba16Float),
                transform: TextureTransform(offset: SIMD2(0.25, -0.5))
            ),
            scratch: [
                ScratchTexture(size: PixelSize(width: 160, height: 90), format: .r16Float),
                ScratchTexture(size: PixelSize(width: 640, height: 360), format: .rgba32Float),
            ]
        ))
        #expect(module.fixture.text("probe_context") == [
            "input 640x360 bgr10a2Unorm 0.0,0.125", "hook scaled scaled 1280x720",
            #"properties array=[int(1),string("a")] bool=bool(true) com.example.strength=int(40) double=double(0.5) "#
                + #"null=null size={height:int(9),width:int(7)} string=string("s") time=double(1.5) whole=int(2)"#,
            "peaks 1000.0 203.5", "MAIN 320x180 rgb10a2Unorm 0.5,-0.25",
        ].joined(separator: "; "))
        let recorded: [(String, Int64)] = [
            ("probe_configure", 1), ("probe_spec_width", 640), ("probe_spec_height", 360),
            ("probe_spec_format", Int64(FLOW_DISPLAY_FORMAT_BGR10A2)), ("probe_spec_offset_y", 125),
        ]
        for (name, value) in recorded {
            #expect(module.fixture.counter(name) == value, "\(name)")
        }
    }

    @Test(arguments: SDKExample.available) func setQualityReachesTheNode(_ example: SDKExample) async throws {
        let module = try await ActivatedSDKModule(example)
        try module.node("probe").setQuality(1)
        #expect(module.fixture.counter("probe_quality") == 1)
    }

    @Test(arguments: SDKExample.available) func resourcesAreTheBundles(_ example: SDKExample) async throws {
        let module = try await ActivatedSDKModule(example)
        let library = module.fixture.bundle.url.appending(path: "Contents/Resources/Invert.metallib")
        #expect(module.fixture.text("library") == library.path(percentEncoded: false))
        let spec = NodeSpec(texture: TextureSpec(size: PixelSize(width: 2, height: 2), pixelFormat: .bgra8Unorm))
        let context = NodeContext(hook: .main, scaledSize: spec.texture.size)
        #expect(try module.node("invert").configure(input: spec, context: context) == NodeTextures(output: spec))
        try FileManager.default.removeItem(at: library)
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_FAILED, message: "no Invert.metallib")) {
            try module.node("invert").configure(input: spec, context: context)
        }
    }

    @Test(.requiresMetal4, arguments: SDKExample.available) func prepareMakesTheResidencySet(_ example: SDKExample) async throws {
        let module = try await ActivatedSDKModule(example)
        let device = try #require(MTLCreateSystemDefaultDevice())
        try module.node("probe").prepare(device: device)
        #expect(try module.node("probe").residencySet != nil)
        #expect(try module.node("invert").residencySet == nil)
        #expect(module.fixture.counter("probe_prepare") == 1)
    }

    /// As for the C module's: a failed `prepare` is not tried again, and leaves the node out of later plans.
    @Test(.requiresMetal4, arguments: SDKExample.available) func prepareFailureLeavesTheNodeOut(_ example: SDKExample) async throws {
        let module = try await ActivatedSDKModule(example)
        let device = try #require(MTLCreateSystemDefaultDevice())
        let failure = NativeModuleError.prepareFailed("broken on purpose (failed)")
        #expect(throws: failure) { try module.node("broken").prepare(device: device) }
        let spec = NodeSpec(texture: TextureSpec(size: PixelSize(width: 2, height: 2), pixelFormat: .bgra8Unorm))
        #expect(throws: failure) { try module.node("broken").configure(input: spec, context: NodeContext(hook: .main, scaledSize: spec.texture.size)) }
        #expect(module.fixture.counter("broken_prepare") == 1)
    }

    @Test(.requiresMetal4, arguments: SDKExample.available) func invertDrawsAsInvertNode(_ example: SDKExample) async throws {
        let module = try await ActivatedSDKModule(example)
        let runner = try NodePassRunner()
        let input = try runner.texture(width: 7, height: 5) { x, y in SIMD4(Float(x) / 7, Float(y) / 5, 0.25, 0.75) }
        var drawn: [[SIMD4<Float>]] = []
        for node in try [module.node("invert"), InvertNode()] {
            try node.prepare(device: runner.device)
            let output = try runner.texture(width: 7, height: 5)
            try runner.run(textures: [input, output]) { encoder in
                node.encode(encoder, pass: runner.pass(input: input, output: output))
            }
            drawn.append(runner.pixels(of: output))
        }
        #expect(drawn[0] == drawn[1])
        #expect(module.fixture.counter("invert_encode") == 1)
    }
}

/// `MemoryLayout<T>.size` from the type metadata, as HostLayoutProbe.swift's.
@inline(never) @_optimize(none)
private func genericSize<T>(_: T.Type) -> Int {
    MemoryLayout<T>.size
}
