// A module written with FlowModuleSDK, for FlowExternalTests: an `sdk` media source, a demuxer of synthetic media,
// video, audio, and subtitle decoders that make their output from the packet bytes, and the Display Graph nodes `invert`
// (FlowMetal's flow_invert, from Contents/Resources/Invert.metallib) and `probe` (records what Flow passes and calls no
// Metal), as SyntheticNode.m's. Tests build it with swiftc into a .flowmodule bundle, the SDK linked statically as
// authors' builds do, and read its counters through flow_test_counter and flow_test_text, as for SyntheticModule.c.
//
// Media at sdk://media (also sdk://broken, sdk://opener): "FLOWSDK", then the packet count per track (4). Packets cycle
// video (track 0), audio (1), subtitles (2); each is 4 bytes, [index, track, 0, 0], at index / 25 s.
//
// The entry point fails with FLOW_ERROR_INCOMPATIBLE if Flow lacks media.demuxer.
import CoreVideo
import FlowModuleSDK
import Foundation
import Metal
import Synchronization

@_cdecl("flow_module_v0")
public func flowModuleV0(host: UnsafeRawPointer?, module: UnsafeMutableRawPointer?, error: UnsafeMutableRawPointer?) -> Int32 {
    count("entry")
    return FlowModuleSDK.entry(SDKModule.self, host: host, module: module, error: error)
}

// MARK: Counters

private let counters = Mutex<[String: Int64]>([:])
/// Addresses of C strings, never freed.
private let texts = Mutex<[String: UInt]>([:])

private func count(_ name: String) {
    counters.withLock { $0[name, default: 0] += 1 }
}

private func store(_ name: String, _ value: Int64) {
    counters.withLock { $0[name] = value }
}

private func store(_ name: String, text: String) {
    let copy = UInt(bitPattern: strdup(text))
    texts.withLock { $0[name] = copy }
}

/// What probe's `encode` records: fixed slots, as the counters' dictionary allocates in unoptimized builds.
private enum Recorded: Int {
    case encode, bindings, bindingOffsetY, bindingMultiplier, inputOffsetX, inputMultiplier, uniforms, headroom, frameInfoLength, frame, scratch

    static let names = [
        "probe_encode", "probe_bindings", "probe_binding_offset_y", "probe_binding_multiplier", "probe_input_offset_x",
        "probe_input_multiplier", "probe_uniforms", "probe_headroom", "probe_frame_info_length", "probe_frame", "probe_scratch",
    ]
}

/// Zeroed slots, written by the thread that encodes and read by the test after it.
private nonisolated(unsafe) let recorded = calloc(Recorded.names.count, MemoryLayout<Int64>.size).unsafelyUnwrapped
    .bindMemory(to: Int64.self, capacity: Recorded.names.count)

private func record(_ slot: Recorded, _ value: Int64) {
    recorded[slot.rawValue] = value
}

/// The counter `name`, 0 if never counted.
@_cdecl("flow_test_counter")
public func flowTestCounter(_ name: UnsafePointer<CChar>) -> Int64 {
    let name = String(cString: name)
    if let slot = Recorded.names.firstIndex(of: name) { return recorded[slot] }
    return counters.withLock { $0[name] ?? 0 }
}

/// "storage": the directory storage_directory returned; "open_failure": the message of the opener's failure;
/// "probe_context": the context of probe's last configure, as the SDK read it; "module_id": `host.moduleID`;
/// "register_failure": the message of the last registration that failed.
@_cdecl("flow_test_text")
public func flowTestText(_ name: UnsafePointer<CChar>) -> UnsafePointer<CChar> {
    let address = texts.withLock { $0[String(cString: name)] } ?? UInt(bitPattern: strdup(""))
    // swiftlint:disable:next force_unwrapping - strdup's result.
    return UnsafePointer(bitPattern: address)!
}

/// Registers a demuxer through the registry of the last activation, as a module that kept it would; the result.
@_cdecl("flow_test_register_again")
public func flowTestRegisterAgain() -> Int32 {
    MainActor.assumeIsolated {
        guard let registry = keptRegistry else { return -1 }
        do throws(ModuleError) {
            try registry.register(SDKDemuxerFactory(id: "com.example.sdk.late"))
            return 0
        } catch {
            return error.code.rawValue
        }
    }
}

@MainActor private var keptRegistry: ComponentRegistry?

// MARK: Module

final class SDKModule: FlowModule {
    static let uses: Set<Capability> = Capability.all.union(["x-unknown-to-flow"])
    nonisolated(unsafe) static var host: ModuleHost?

    init(host: ModuleHost) throws {
        guard host.capabilities.contains(.mediaDemuxer) else { throw ModuleError(.incompatible, "Flow lacks media.demuxer") }
        store("host_capabilities", Int64(host.capabilities.count))
        store("module_id", text: host.moduleID)
        Self.host = host
    }

    deinit {
        count("module_destroy")
    }

    func activate(_ components: ComponentRegistry) throws {
        count("activate")
        keptRegistry = components
        let host = Self.host
        host?.log(.default, "sdk module activated")
        if let directory = try? host?.storageDirectory() { store("storage", text: directory.path(percentEncoded: false)) }
        registered("source") { try components.register(SDKSourceFactory()) }
        registered("demuxer") { try components.register(SDKDemuxerFactory(id: "com.example.sdk.demuxer")) }
        registered("video") { try components.register(SDKVideoDecoderFactory()) }
        registered("audio") { try components.register(SDKAudioDecoderFactory()) }
        registered("subtitle") { try components.register(SDKSubtitleDecoderFactory()) }
        if let host {
            registered("invert") { try components.register(SDKInvertNode(host: host)) }
            registered("probe") { try components.register(SDKProbeNode()) }
        }
    }

    func deactivate() { count("deactivate") }

    /// Stores the code `register_<kind>` failed with, or 0.
    private func registered(_ kind: String, _ register: () throws -> Void) {
        do {
            try register()
            store("register_\(kind)", 0)
        } catch {
            store("register_\(kind)", Int64((error as? ModuleError)?.code.rawValue ?? -1))
            store("register_failure", text: (error as? ModuleError)?.message ?? String(describing: error))
        }
    }
}

/// Counts its release in "factory_destroy".
class CountedFactory: @unchecked Sendable {
    // @unchecked Sendable: no state.
    deinit {
        count("factory_destroy")
    }
}

// MARK: Media source

final class SDKSourceFactory: CountedFactory, MediaSourceFactory, @unchecked Sendable {
    let id = "com.example.sdk.source"
    let schemes: Set<String> = ["sdk"]

    func open(_ url: URL) throws -> SDKSource {
        guard url.host() != "fail" else { throw ModuleError(.failed, "cannot open \(url.absoluteString)") }
        return SDKSource(url: url)
    }
}

final class SDKSource: MediaSource {
    let url: URL
    let bytes = Array("FLOWSDK".utf8) + [4]
    private let cancelled = Atomic<Bool>(false)

    init(url: URL) {
        self.url = url
    }

    deinit {
        count("source_destroy")
    }

    var isSeekable: Bool { true }
    var length: Int64? { Int64(bytes.count) }

    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int {
        guard !cancelled.load(ordering: .relaxed) else { throw ModuleError(.failed, "cancelled") }
        guard offset >= 0 else { throw ModuleError(.failed, "negative offset") }
        guard offset < bytes.count else { return 0 }
        let length = min(buffer.count, bytes.count - Int(offset))
        buffer.copyBytes(from: bytes[Int(offset)..<Int(offset) + length])
        return length
    }

    func cancel() {
        cancelled.store(true, ordering: .relaxed)
        count("source_cancel")
    }
}

// MARK: Demuxer

/// The packet count per track of sdk media in `source`; `nil` for other media.
private func header(_ source: HostMediaSource) -> Int? {
    var bytes = [UInt8](repeating: 0, count: 8)
    guard let length = try? bytes.withUnsafeMutableBytes({ try source.read(into: $0, at: 0) }), length == 8,
          bytes[0..<7].elementsEqual("FLOWSDK".utf8)
    else { return nil }
    return Int(bytes[7])
}

final class SDKDemuxerFactory: CountedFactory, DemuxerFactory, @unchecked Sendable {
    let id: String

    init(id: String) {
        self.id = id
    }

    func probe(_ source: HostMediaSource) -> ProbeScore {
        header(source) == nil ? .unsupported : .certain
    }

    func make(_ source: HostMediaSource, opener: MediaOpener) throws -> SDKDemuxer {
        guard let packets = header(source) else { throw ModuleError(.failed, "not sdk media") }
        if source.url.host() == "opener" { use(opener) }
        return SDKDemuxer(source: source, packetsPerTrack: packets, broken: source.url.host() == "broken")
    }

    /// sdk://opener: opens sdk://media and sdk://fail through the opener, as a playlist would its segments.
    private func use(_ opener: MediaOpener) {
        let media = URL(string: "sdk://media")!, failing = URL(string: "sdk://fail")!
        if let opened = try? opener.open(media), header(opened) != nil {
            count("opened")
        }
        do {
            _ = try opener.open(failing)
        } catch {
            count("open_failed")
            store("open_failure", text: error.message)
        }
    }
}

/// Bytes a packet points into; counts its release in "packet_release".
final class PacketStorage: Sendable {
    // Immutable after init; freed in deinit.
    nonisolated(unsafe) let bytes: UnsafeMutableRawBufferPointer

    init(_ values: [UInt8], padding: Int) {
        bytes = .allocate(byteCount: values.count + padding, alignment: 1)
        bytes.initializeMemory(as: UInt8.self, repeating: 0)
        bytes.copyBytes(from: values)
    }

    deinit {
        bytes.deallocate()
        count("packet_release")
    }
}

final class SDKDemuxer: Demuxer {
    let tracks: [Track] = [
        Track(
            index: 0,
            format: .video(VideoFormat(
                codec: "sdktest", codecTag: 0x7364_6B74, profile: 1, bitDepth: 8, chromaFormat: .yuv420, chromaBitDepth: 8,
                size: PixelSize(width: 64, height: 48),
                color: ColorInfo(primaries: 9, transfer: 16, matrix: 9, range: .full, chromaLocation: 2),
                hdr: HDRMetadata(
                    displayPrimaries: [SIMD2(0.708, 0.292), SIMD2(0.170, 0.797), SIMD2(0.131, 0.046), SIMD2(0.3127, 0.3290)],
                    displayLuminance: 0.005...1000, maxCLL: 1000, maxFALL: 400
                ),
                geometry: FrameGeometry(rotation: 90, mirrored: true, pixelAspectRatio: Rational(4, 3)),
                frameRate: Rational(25, 1), reorderDepth: 1, extradata: [1, 2, 3, 4]
            )),
            duration: MediaTime(value: 1, timescale: 1), isDefault: true, language: "en", title: "SDK"
        ),
        Track(index: 1, format: .audio(AudioFormat(
            codec: "sdktest-pcm", sampleRate: 48_000, channelCount: 2, channelMask: 3, blockAlign: 8, extradata: [1, 2, 3, 4]
        ))),
        Track(index: 2, format: .subtitle(SubtitleFormat(
            codec: "sdktest-ass", size: PixelSize(width: 640, height: 480), extradata: Array("[Script Info]\nScriptType: v4.00+\n".utf8)
        ))),
    ]
    let attachments = [Attachment(name: "font.ttf", mimeType: "font/ttf", data: Array("ttf".utf8))]
    private let source: HostMediaSource
    private let packetsPerTrack: Int
    private let broken: Bool
    private var next = 0
    private var read = 0
    private var enabled: Set<Int> = []
    private let cancelled = Atomic<Bool>(false)

    init(source: HostMediaSource, packetsPerTrack: Int, broken: Bool) {
        self.source = source
        self.packetsPerTrack = packetsPerTrack
        self.broken = broken
    }

    deinit {
        count("demuxer_destroy")
    }

    func setEnabledTracks(_ indices: Set<Int>) {
        enabled = indices
        count("enabled_tracks")
    }

    func readPacket() throws -> Packet? {
        guard !cancelled.load(ordering: .relaxed) else { throw ModuleError(.failed, "cancelled") }
        guard !broken || read < 2 else { throw ModuleError(.failed, "broken stream") }
        while next < packetsPerTrack * 3 {
            let index = next / 3, track = next % 3
            next += 1
            guard enabled.contains(track) else { continue }
            read += 1
            let storage = PacketStorage([UInt8(index), UInt8(track), 0, 0], padding: 8)
            return Packet(
                trackIndex: track, pts: MediaTime(value: Int64(index), timescale: 25), dts: MediaTime(value: Int64(index), timescale: 25),
                duration: MediaTime(value: 1, timescale: 25), isKeyframe: true,
                bytes: UnsafeRawBufferPointer(rebasing: storage.bytes[0..<4]),
                // swiftlint:disable:next force_unwrapping - Set by the entry point, before any demuxer.
                owner: SDKModule.host!.makeReference(to: storage),
                trim: SampleTrim(start: track == 1 && index == 0 ? 2 : 0), padding: 8
            )
        }
        return nil
    }

    func seek(to time: MediaTime, mode: SeekMode) throws {
        let index = Int(time.value * 25 / Int64(time.timescale))
        guard index <= packetsPerTrack else { throw ModuleError(.failed, "seek past the end") }
        next = max(index, 0) * 3
    }

    func cancel() {
        cancelled.store(true, ordering: .relaxed)
        count("demuxer_cancel")
    }
}

// MARK: Video decoder

final class SDKVideoDecoderFactory: CountedFactory, VideoDecoderFactory, @unchecked Sendable {
    let id = "com.example.sdk.video"

    func support(for format: VideoFormat, accepting: Set<VideoPixelFormat>) -> DecoderSupport {
        guard format.codec.hasPrefix("sdktest") else { return .none(reason: "only sdktest") }
        return accepting.contains(.nv12) ? .software : .none(reason: "NV12 is not accepted")
    }

    func make(_ configuration: VideoDecoderConfiguration, sink: FrameSink) throws -> SDKVideoDecoder {
        store("held_frames", Int64(configuration.heldFrames))
        if configuration.background { count("background") }
        // sdktest-bad: a layout the display never accepts, which Flow refuses.
        let output: VideoPixelFormat = configuration.format.codec == "sdktest-bad" ? .p010 : .nv12
        return try SDKVideoDecoder(configuration.format.size, output: output, sink: sink)
    }
}

/// Holds back one frame, with a count on its packet's owner, as a decoder that reorders does.
final class SDKVideoDecoder: VideoDecoder {
    let outputFormat: VideoPixelFormat
    let outputDelay = 1
    private let sink: FrameSink
    private let pool: CVPixelBufferPool
    private var held: (frame: VideoFrame, owner: HostReference?)?

    init(_ size: PixelSize, output: VideoPixelFormat, sink: FrameSink) throws {
        outputFormat = output
        self.sink = sink
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: output.rawValue, kCVPixelBufferWidthKey: size.width, kCVPixelBufferHeightKey: size.height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        guard let pool else { throw ModuleError(.failed, "no pixel buffer pool") }
        self.pool = pool
    }

    deinit {
        held?.owner?.release()
        count("video_destroy")
    }

    func decode(_ packet: Packet) throws {
        let first = packet.bytes.first ?? 0
        if first == UInt8(ascii: "E") { throw ModuleError(.failed, "corrupt packet") }
        if first == UInt8(ascii: "R") { throw ModuleError(.resetRequired, "lost the session") }
        guard !packet.isDiscardable, let pts = packet.pts else { return }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard let buffer else { throw ModuleError(.failed, "no pixel buffer") }
        pushHeld()
        packet.owner?.retain()
        let frame = VideoFrame(
            pixelBuffer: buffer, pts: pts, duration: packet.duration,
            color: ColorInfo(primaries: 9, transfer: 16, matrix: 9, range: .full, chromaLocation: 2),
            geometry: FrameGeometry(rotation: 90, mirrored: true, pixelAspectRatio: Rational(4, 3)), generation: packet.generation
        )
        held = (frame, packet.owner)
    }

    func drain() throws {
        pushHeld()
    }

    func flush() {
        held?.owner?.release()
        held = nil
        count("video_flush")
    }

    private func pushHeld() {
        guard let held else { return }
        sink.push(held.frame)
        held.owner?.release()
        self.held = nil
    }
}

// MARK: Audio decoder

final class SDKAudioDecoderFactory: CountedFactory, AudioDecoderFactory, @unchecked Sendable {
    let id = "com.example.sdk.audio"

    func support(for format: AudioFormat) -> DecoderSupport {
        format.codec == "sdktest-pcm" ? .software : .none(reason: "only sdktest-pcm")
    }

    func make(_ format: AudioFormat, output: PCMFormat, sink: PCMSink) throws -> SDKAudioDecoder {
        guard (1...8).contains(output.channelCount) else { throw ModuleError(.failed, "1 to 8 channels") }
        return SDKAudioDecoder(channels: output.channelCount, sink: sink)
    }

    func passthroughFormat(for format: AudioFormat) -> PCMFormat? {
        format.codec == "eac3" ? PCMFormat(sampleRate: 192_000, channelCount: 2, passthrough: "eac3") : nil
    }
}

/// Four frames of `bytes[0] / 255` per packet, less its start trim.
final class SDKAudioDecoder: AudioDecoder {
    private let channels: Int
    private let sink: PCMSink

    init(channels: Int, sink: PCMSink) {
        self.channels = channels
        self.sink = sink
    }

    deinit {
        count("audio_destroy")
    }

    func decode(_ packet: Packet) throws {
        if packet.bytes.first == UInt8(ascii: "E") { throw ModuleError(.failed, "corrupt packet") }
        guard !packet.isDiscardable else { return }
        let frames = 4 - min(Int(packet.trim.start), 4)
        let samples = [Float](repeating: Float(packet.bytes.first ?? 0) / 255, count: frames * channels)
        samples.withUnsafeBufferPointer { sink.write($0, pts: packet.pts) }
    }

    func drain() throws {
        [Float](repeating: 0, count: channels).withUnsafeBufferPointer { sink.write($0, pts: nil) }
    }

    func flush() {}
}

// MARK: Subtitle decoder

final class SDKSubtitleDecoderFactory: CountedFactory, SubtitleDecoderFactory, @unchecked Sendable {
    let id = "com.example.sdk.subtitle"

    func support(for format: SubtitleFormat) -> DecoderSupport {
        ["sdktest-ass", "sdktest-bitmap"].contains(format.codec) ? .software : .none(reason: "only sdktest-ass and sdktest-bitmap")
    }

    func make(_ format: SubtitleFormat) throws -> SDKSubtitleDecoder {
        SDKSubtitleDecoder(kind: format.codec == "sdktest-bitmap" ? .bitmap : .ass)
    }
}

final class SDKSubtitleDecoder: SubtitleDecoder {
    let kind: SubtitleKind

    init(kind: SubtitleKind) {
        self.kind = kind
    }

    deinit {
        count("subtitle_destroy")
    }

    var assHeader: String? { kind == .ass ? "[Script Info]\nScriptType: v4.00+\n" : nil }

    func decode(_ packet: Packet, into events: SubtitleEventSink) throws {
        if packet.bytes.first == UInt8(ascii: "E") { throw ModuleError(.failed, "corrupt packet") }
        guard let pts = packet.pts else { return }
        switch kind {
        case .ass:
            events.add(ASSEvent(pts: pts, duration: packet.duration, line: "0,0,Default,,0,0,0,,SDK"))
        case .bitmap:
            let pixels: [UInt8] = [255, 255, 255, 255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255, 255]
            let rect = BitmapRect(frame: PixelRect(x: 10, y: 20, width: 2, height: 2), stride: 8, pixels: pixels)
            events.add(BitmapEvent(pts: pts, duration: nil, canvasSize: PixelSize(width: 640, height: 480), rects: [rect]))
        }
    }

    func flush() {}
}

// MARK: Display nodes

/// Holds what `prepare` made; read on the Render thread after it, when the lock is free but for a moment.
final class Prepared<Value>: @unchecked Sendable {
    // @unchecked Sendable: the value is guarded by `lock`, and Metal objects may be used on any thread.
    private let lock = NSLock()
    private var stored: Value?

    var value: Value? { lock.withLock { stored } }

    /// Keeps the first value `make` returns.
    func make(_ make: () throws -> Value) rethrows {
        guard value == nil else { return }
        let made = try make()
        lock.withLock { stored = stored ?? made }
    }
}

final class SDKInvertNode: Metal4ShaderNode {
    let descriptor = NodeDescriptor(id: "com.example.sdk.invert", hook: .main, isPointwise: true)
    let host: ModuleHost
    private let kernel = Prepared<(state: any MTLComputePipelineState, table: any MTL4ArgumentTable)>()

    init(host: ModuleHost) {
        self.host = host
    }

    deinit {
        count("node_destroy")
    }

    private var library: URL {
        get throws { try host.resourcesDirectory().appending(path: "Invert.metallib") }
    }

    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        guard try FileManager.default.fileExists(atPath: library.path(percentEncoded: false)) else {
            throw ModuleError(.failed, "no Invert.metallib")
        }
        return NodeTextures(output: input)
    }

    func prepare(device: any MTLDevice) throws {
        count("invert_prepare")
        try kernel.make {
            guard let function = try device.makeLibrary(URL: library).makeFunction(name: "flow_invert") else {
                throw ModuleError(.failed, "no flow_invert")
            }
            let descriptor = MTL4ArgumentTableDescriptor()
            descriptor.maxTextureBindCount = 2
            return try (device.makeComputePipelineState(function: function), device.makeArgumentTable(descriptor: descriptor))
        }
    }

    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) {
        count("invert_encode")
        guard let (state, table) = kernel.value else { return }
        table.setTexture(pass.input.texture.gpuResourceID, index: 0)
        table.setTexture(pass.output.gpuResourceID, index: 1)
        encoder.setComputePipelineState(state)
        encoder.setArgumentTable(table)
        let width = state.threadExecutionWidth
        encoder.dispatchThreads(
            threadsPerGrid: MTLSize(width: pass.output.width, height: pass.output.height, depth: 1),
            threadsPerThreadgroup: MTLSize(width: width, height: max(state.maxTotalThreadsPerThreadgroup / width / 2, 1), depth: 1)
        )
    }
}

/// `value` as text, keys sorted.
private func describe(_ value: PropertyValue) -> String {
    switch value {
    case .array(let values): "[\(values.map(describe).joined(separator: ","))]"
    case .object(let values): "{\(values.sorted { $0.key < $1.key }.map { "\($0.key):\(describe($0.value))" }.joined(separator: ","))}"
    default: "\(value)"
    }
}

/// Records what Flow passes; `encode` must not allocate, as on the Render thread. Fractions are stored × 1000.
final class SDKProbeNode: Metal4ShaderNode {
    let descriptor = NodeDescriptor(
        id: "com.example.sdk.probe", hook: .scaled, readsInput: false, colorSpace: .linearRGB, qualityLevels: 2,
        properties: ["com.example.strength"], bindings: ["MAIN", "NATIVE"], savedTexture: "PROBE"
    )
    private let residency = Prepared<any MTLResidencySet>()

    deinit {
        count("node_destroy")
    }

    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        count("probe_configure")
        let main = context.bindings["MAIN"]
        store("probe_context", text: [
            "input \(input.size.width)x\(input.size.height) \(input.pixelFormat) \(input.offset.x),\(input.offset.y)",
            "hook \(context.hook) scaled \(context.scaledSize.width)x\(context.scaledSize.height)",
            "properties \(context.properties.sorted { $0.key < $1.key }.map { "\($0.key)=\(describe($0.value))" }.joined(separator: " "))",
            "peaks \(context.sourcePeak.map { "\($0)" } ?? "none") \(context.targetPeak.map { "\($0)" } ?? "none")",
            "MAIN \(main.map { "\($0.size.width)x\($0.size.height) \($0.pixelFormat) \($0.offset.x),\($0.offset.y)" } ?? "none")",
        ].joined(separator: "; "))
        let output = NodeSpec(size: PixelSize(width: input.size.width * 2, height: input.size.height), pixelFormat: .rgba16Float, offset: SIMD2(0.25, -0.5))
        let quarter = PixelSize(width: input.size.width / 4, height: input.size.height / 4)
        return NodeTextures(output: output, scratch: [ScratchTexture(size: quarter, format: .r16Float), ScratchTexture(size: input.size, format: .rgba32Float)])
    }

    func setQuality(_ level: Int) {
        store("probe_quality", Int64(level))
    }

    func prepare(device: any MTLDevice) throws {
        count("probe_prepare")
        try residency.make { try device.makeResidencySet(descriptor: MTLResidencySetDescriptor()) }
    }

    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) {
        record(.encode, recorded[Recorded.encode.rawValue] + 1)
        record(.bindings, Int64(pass.bindings.count))
        // The count, and the width of the last, which reads the texture Flow passed.
        record(.scratch, Int64(pass.scratch.count) * 1000 + Int64(pass.scratch.isEmpty ? 0 : pass.scratch[pass.scratch.count - 1].width))
        if pass.bindings.count > 1 {
            record(.bindingOffsetY, Int64((pass.bindings[1].offset.y * 1000).rounded()))
            record(.bindingMultiplier, Int64((pass.bindings[1].multiplier * 1000).rounded()))
        }
        record(.inputOffsetX, Int64((pass.input.offset.x * 1000).rounded()))
        record(.inputMultiplier, Int64((pass.input.multiplier * 1000).rounded()))
        record(.uniforms, Int64(pass.uniformLength))
        record(.headroom, Int64((pass.headroom * 1000).rounded()))
        record(.frameInfoLength, Int64(Metal4NodePass.frameInfoLength))
        withUnsafeTemporaryAllocation(byteCount: Metal4NodePass.frameInfoLength, alignment: 16) { frameInfo in
            let frameInfo = frameInfo.baseAddress.unsafelyUnwrapped
            pass.storeFrameInfo(at: frameInfo)
            // FlowFrameInfo.frame, after the float4 size and float2 textureOffset.
            record(.frame, Int64(frameInfo.load(fromByteOffset: 24, as: UInt32.self)))
        }
    }

    var residencySet: (any MTLResidencySet)? { residency.value }
}
