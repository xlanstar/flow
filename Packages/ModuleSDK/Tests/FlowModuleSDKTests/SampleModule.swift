import CoreVideo
import Darwin
import FlowModuleSDK
import FlowModuleSDKTesting
import Foundation
import Metal
import Synchronization

// The SDK's example of SDK/conformance/SPEC.md (in the Flow repository), for the SDK's tests: it runs in TestHost, one
// image for every test, so it logs what SPEC.md records through `TestHost.logs` instead of exporting it.

/// The entry point, exported as a C target's is, for `TestHost()`.
@_cdecl("flow_module_v0")
public func sampleModuleV0(host: UnsafeRawPointer?, module: UnsafeMutableRawPointer?, error: UnsafeMutableRawPointer?) -> Int32 {
    FlowModuleSDK.entry(SampleModule.self, host: host, module: module, error: error)
}

/// The id its components' ids start with: flowmodule.json's.
let sampleModuleID = "com.example.sample"

extension ModuleHost {
    /// Logs an event SPEC.md counts.
    func count(_ name: String) {
        log(.info, name)
    }

    /// Logs a value or text SPEC.md records.
    func record(_ name: String, _ value: some CustomStringConvertible) {
        log(.info, "\(name) \(value)")
    }
}

/// SPEC.md's `strength` property.
let sampleStrength = PropertyDescriptor(
    name: "\(sampleModuleID).strength",
    kind: .double(default: 40, range: 0...100),
    savable: true,
    summary: "Strength of the example's nodes, 0 ... 100 (clamped)."
)

final class SampleModule: FlowModule {
    static let uses: Set<Capability> = Capability.all.union(["x-unknown-to-flow"])

    let host: ModuleHost

    init(host: ModuleHost) throws {
        host.record("module_id", host.moduleID)
        host.record("host_capabilities", host.capabilities.count)
        guard host.capabilities.contains(.mediaDemuxer) else { throw ModuleError(.incompatible, "Flow lacks media.demuxer") }
        self.host = host
    }

    deinit {
        host.count("module_destroy")
    }

    func activate(_ components: ComponentRegistry) throws {
        host.count("activate")
        host.log(.default, "synthetic module activated")
        if let directory = try? host.storageDirectory() { host.record("storage", directory.path(percentEncoded: false)) }
        if let library = SampleInvertNode.library(host) { host.record("library", library.path(percentEncoded: false)) }
        registered("source") { try components.register(SampleSourceFactory()) }
        registered("demuxer") { try components.register(SampleDemuxerFactory(host: host)) }
        registered("video") { try components.register(SampleVideoDecoderFactory(host: host)) }
        registered("audio") { try components.register(SampleAudioDecoderFactory()) }
        registered("subtitle") { try components.register(SampleSubtitleDecoderFactory()) }
        registered("strength") { try components.register(sampleStrength) }
        registered("inversion") { try components.register(SampleInversionType(host: host)) }
        registered("invert") { try components.register(SampleInvertNode(host: host)) }
        registered("probe") { try components.register(SampleProbeNode(host: host)) }
        registered("broken") { try components.register(SampleBrokenNode(host: host)) }
    }

    func deactivate() {
        host.count("deactivate")
    }

    /// Records the code `register_<name>` failed with, or 0.
    private func registered(_ name: String, _ register: () throws -> Void) {
        do {
            try register()
            host.record("register_\(name)", 0)
        } catch {
            host.record("register_\(name)", (error as? ModuleError)?.code.rawValue ?? -1)
            host.record("register_failure", (error as? ModuleError)?.message ?? String(describing: error))
        }
    }
}

// MARK: Media source

struct SampleSourceFactory: MediaSourceFactory {
    let id = "\(sampleModuleID).source"
    let schemes: Set<String> = ["test", "TEST2"]

    func open(_ url: URL) throws -> SampleSource {
        guard url.absoluteString != "test://fail" else { throw ModuleError(.failed, "cannot open \(url.absoluteString)") }
        return SampleSource(url: url)
    }
}

final class SampleSource: MediaSource {
    let url: URL
    let bytes: [UInt8]
    private let cancelled = Atomic<Bool>(false)

    init(url: URL) {
        self.url = url
        let packets: UInt8 = switch url.absoluteString {
        case "test://static": 255
        case "test://long": 25
        default: 4
        }
        bytes = Array((url.absoluteString == "test://other" ? "NOTFLOW!" : "FLOWTEST").utf8) + [packets]
    }

    var isSeekable: Bool { true }
    var length: Int64? { Int64(bytes.count) }

    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int {
        guard !cancelled.load(ordering: .relaxed) else { throw ModuleError(.failed, "cancelled") }
        guard offset >= 0 else { throw ModuleError(.failed, "negative offset") }
        guard offset < bytes.count else { return 0 }
        let count = min(buffer.count, bytes.count - Int(offset))
        buffer.copyBytes(from: bytes[Int(offset)..<Int(offset) + count])
        return count
    }

    func cancel() {
        cancelled.store(true, ordering: .relaxed)
    }
}

// MARK: Demuxer

/// The packet count per track of synthetic media in `source`; `nil` for other media.
private func header(_ source: some MediaSource) -> Int? {
    var bytes = [UInt8](repeating: 0, count: 9)
    guard let count = try? bytes.withUnsafeMutableBytes({ try source.read(into: $0, at: 0) }), count == 9,
          bytes[0..<8].elementsEqual("FLOWTEST".utf8)
    else { return nil }
    return Int(bytes[8])
}

struct SampleDemuxerFactory: DemuxerFactory {
    let id = "\(sampleModuleID).demuxer"
    let host: ModuleHost

    func probe(_ source: HostMediaSource) -> ProbeScore {
        header(source) == nil ? .unsupported : .certain
    }

    func make(_ source: HostMediaSource, opener: MediaOpener) throws -> SampleDemuxer {
        guard let count = header(source) else { throw ModuleError(.failed, "not synthetic media") }
        let url = source.url.absoluteString
        if url == "test://opener" {
            if let opened = try? opener.open(URL(string: "test://media")!), header(opened) != nil {
                host.count("opened")
            }
            do {
                _ = try opener.open(URL(string: "test://fail")!)
            } catch {
                host.count("open_failed")
                host.record("open_failure", error.message)
            }
        }
        return SampleDemuxer(packetsPerTrack: count, broken: url == "test://broken", shared: url == "test://static", host: host)
    }
}

/// Bytes a packet points into.
final class PacketStorage: Sendable {
    // Freed in deinit; written only by the demuxer, before Flow reads them.
    nonisolated(unsafe) let bytes: UnsafeMutableRawBufferPointer

    init(_ values: [UInt8], padding: Int) {
        bytes = .allocate(byteCount: values.count + padding, alignment: 1)
        bytes.initializeMemory(as: UInt8.self, repeating: 0)
        bytes.copyBytes(from: values)
    }

    deinit {
        bytes.deallocate()
    }
}

final class SampleDemuxer: Demuxer {
    static let assHeader = "[Script Info]\nScriptType: v4.00+\n"
    static let video = VideoFormat(
        codec: "flowtest", codecTag: 0x6674_7374, profile: 1, bitDepth: 8, chromaFormat: .yuv420, chromaBitDepth: 8,
        size: PixelSize(width: 64, height: 48),
        color: ColorInfo(primaries: 9, transfer: 16, matrix: 9, range: .full, chromaLocation: 2),
        hdr: HDRMetadata(
            displayPrimaries: [SIMD2(0.708, 0.292), SIMD2(0.170, 0.797), SIMD2(0.131, 0.046), SIMD2(0.3127, 0.3290)],
            displayLuminance: 0.005...1000, maxCLL: 1000, maxFALL: 400
        ),
        geometry: FrameGeometry(rotation: 90, mirrored: true, pixelAspectRatio: Rational(4, 3)),
        frameRate: Rational(25, 1), reorderDepth: 1, extradata: [1, 2, 3, 4]
    )
    static let audio = AudioFormat(codec: "flowtest-pcm", sampleRate: 48_000, channelCount: 2, channelMask: 3, blockAlign: 8, extradata: [1, 2, 3, 4])
    static let subtitle = SubtitleFormat(codec: "flowtest-ass", size: PixelSize(width: 640, height: 480), extradata: Array(assHeader.utf8))

    static let tracks: [Track] = [
        Track(index: 0, format: .video(video), duration: MediaTime(value: 1, timescale: 1), isDefault: true, language: "en", title: "Synthetic"),
        Track(index: 1, format: .audio(audio), duration: MediaTime(value: 1, timescale: 1)),
        Track(index: 2, format: .subtitle(subtitle), duration: MediaTime(value: 1, timescale: 1)),
    ]
    var tracks: [Track] { Self.tracks }
    let attachments = [Attachment(name: "font.ttf", mimeType: "font/ttf", data: Array("ttf".utf8))]
    private let packetsPerTrack: Int
    private let broken: Bool
    private let host: ModuleHost
    /// test://static: the bytes and reference every packet shares.
    private let shared: (storage: PacketStorage, owner: HostReference)?
    private var next = 0
    private var read = 0
    private var enabled: Set<Int> = []
    private let cancelled = Atomic<Bool>(false)

    init(packetsPerTrack: Int, broken: Bool, shared: Bool, host: ModuleHost) {
        self.packetsPerTrack = packetsPerTrack
        self.broken = broken
        self.host = host
        let storage = shared ? PacketStorage([0, 0, 0, 0], padding: 8) : nil
        self.shared = storage.map { ($0, host.makeReference(to: $0)) }
    }

    deinit {
        shared?.owner.release()
    }

    func setEnabledTracks(_ indices: Set<Int>) {
        enabled = indices
    }

    func readPacket() throws -> Packet? {
        guard !cancelled.load(ordering: .relaxed) else { throw ModuleError(.failed, "cancelled") }
        guard !broken || read < 2 else { throw ModuleError(.failed, "broken stream") }
        while next < packetsPerTrack * 3 {
            let index = next / 3, track = next % 3
            next += 1
            guard enabled.contains(track) else { continue }
            read += 1
            let values = [UInt8(index), UInt8(track), 0, 0]
            let storage: PacketStorage, owner: HostReference
            if let shared {
                storage = shared.storage
                owner = shared.owner
                storage.bytes.copyBytes(from: values)
                owner.retain()
            } else {
                storage = PacketStorage(values, padding: 8)
                owner = host.makeReference(to: storage)
            }
            let pts = MediaTime(value: Int64(index), timescale: 25)
            return Packet(
                trackIndex: track, pts: pts, dts: pts, duration: MediaTime(value: 1, timescale: 25), isKeyframe: true,
                bytes: UnsafeRawBufferPointer(rebasing: storage.bytes[0..<4]), owner: owner,
                trim: SampleTrim(start: track == 1 && index == 0 ? 2 : 0), padding: 8
            )
        }
        return nil
    }

    func seek(to time: MediaTime, mode: SeekMode) throws {
        let index = time.timescale > 0 ? Int(time.value * 25 / Int64(time.timescale)) : 0
        guard index <= packetsPerTrack else { throw ModuleError(.failed, "seek past the end") }
        next = max(index, 0) * 3
    }

    func cancel() {
        cancelled.store(true, ordering: .relaxed)
    }
}

// MARK: Video decoder

struct SampleVideoDecoderFactory: VideoDecoderFactory {
    let id = "\(sampleModuleID).video"
    let host: ModuleHost

    func support(for format: VideoFormat, accepting: Set<VideoPixelFormat>) -> DecoderSupport {
        guard ["flowtest", "flowtest-bad"].contains(format.codec) else { return .none(reason: "only flowtest") }
        return accepting.contains(.nv12) ? .software : .none(reason: "NV12 is not accepted")
    }

    func make(_ configuration: VideoDecoderConfiguration, sink: FrameSink) throws -> SampleVideoDecoder {
        guard configuration.accepting.contains(.nv12) else { throw ModuleError(.failed, "NV12 is not accepted") }
        host.record("held_frames", configuration.heldFrames)
        if configuration.background { host.count("background") }
        // flowtest-bad: BGRA, a layout the display never accepts, which Flow refuses.
        let output = configuration.format.codec == "flowtest-bad" ? VideoPixelFormat(rawValue: kCVPixelFormatType_32BGRA) : .nv12
        return try SampleVideoDecoder(configuration.format, output: output, sink: sink)
    }
}

/// Holds back one frame, with a count on its packet's owner, as a decoder that reorders does.
final class SampleVideoDecoder: VideoDecoder {
    let outputFormat: VideoPixelFormat
    let outputDelay = 1
    private let sink: FrameSink
    private let pool: CVPixelBufferPool
    private var held: (frame: VideoFrame, owner: HostReference?)?

    init(_ format: VideoFormat, output: VideoPixelFormat, sink: FrameSink) throws {
        outputFormat = output
        self.sink = sink
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: output.rawValue, kCVPixelBufferWidthKey: format.size.width,
            kCVPixelBufferHeightKey: format.size.height, kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        guard let pool else { throw ModuleError(.failed, "no pool") }
        self.pool = pool
    }

    deinit {
        held?.owner?.release()
    }

    func decode(_ packet: Packet) throws {
        let first = packet.bytes.first ?? 0
        if first == UInt8(ascii: "E") { throw ModuleError(.failed, "corrupt packet") }
        if first == UInt8(ascii: "R") { throw ModuleError(.resetRequired, "lost the session") }
        guard !packet.isDiscardable, let pts = packet.pts else { return }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard let buffer else { throw ModuleError(.failed, "no pixel buffer") }
        CVPixelBufferLockBaseAddress(buffer, [])
        CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.storeBytes(of: first, as: UInt8.self)
        CVPixelBufferUnlockBaseAddress(buffer, [])
        pushHeld()
        packet.owner?.retain()
        held = (
            VideoFrame(
                pixelBuffer: buffer, pts: pts, duration: packet.duration,
                color: ColorInfo(primaries: 9, transfer: 16, matrix: 9, range: .full, chromaLocation: 2),
                geometry: FrameGeometry(rotation: 90, mirrored: true, pixelAspectRatio: Rational(4, 3)), generation: packet.generation
            ),
            packet.owner
        )
    }

    func drain() throws {
        pushHeld()
    }

    func flush() {
        held?.owner?.release()
        held = nil
    }

    private func pushHeld() {
        guard let held else { return }
        sink.push(held.frame)
        held.owner?.release()
        self.held = nil
    }
}

// MARK: Audio decoder

struct SampleAudioDecoderFactory: AudioDecoderFactory {
    let id = "\(sampleModuleID).audio"

    func support(for format: AudioFormat) -> DecoderSupport {
        format.codec == "flowtest-pcm" ? .software : .none(reason: "only flowtest-pcm")
    }

    func make(_ format: AudioFormat, output: PCMFormat, sink: PCMSink) throws -> SampleAudioDecoder {
        guard (1...8).contains(output.channelCount) else { throw ModuleError(.failed, "1 to 8 channels") }
        return SampleAudioDecoder(channels: output.channelCount, sink: sink)
    }

    func passthroughFormat(for format: AudioFormat) -> PCMFormat? {
        format.codec == "eac3" ? PCMFormat(sampleRate: 192_000, channelCount: 2, passthrough: "eac3") : nil
    }
}

/// Four frames of `bytes[0] / 255` per packet, less its start trim.
final class SampleAudioDecoder: AudioDecoder {
    private let channels: Int
    private let sink: PCMSink

    init(channels: Int, sink: PCMSink) {
        self.channels = channels
        self.sink = sink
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

struct SampleSubtitleDecoderFactory: SubtitleDecoderFactory {
    let id = "\(sampleModuleID).subtitle"

    func support(for format: SubtitleFormat) -> DecoderSupport {
        ["flowtest-ass", "flowtest-bitmap"].contains(format.codec) ? .software : .none(reason: "only flowtest-ass and flowtest-bitmap")
    }

    func make(_ format: SubtitleFormat) throws -> SampleSubtitleDecoder {
        SampleSubtitleDecoder(kind: format.codec == "flowtest-bitmap" ? .bitmap : .ass)
    }
}

final class SampleSubtitleDecoder: SubtitleDecoder {
    let kind: SubtitleKind

    init(kind: SubtitleKind) {
        self.kind = kind
    }

    var assHeader: String? { kind == .ass ? SampleDemuxer.assHeader : nil }

    func decode(_ packet: Packet, into events: SubtitleEventSink) throws {
        if packet.bytes.first == UInt8(ascii: "E") { throw ModuleError(.failed, "corrupt packet") }
        guard let pts = packet.pts else { return }
        switch kind {
        case .ass:
            events.add(ASSEvent(pts: pts, duration: packet.duration, line: "0,0,Default,,0,0,0,,Synthetic"))
        case .bitmap:
            let pixels: [UInt8] = [255, 255, 255, 255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255, 255]
            let rect = BitmapRect(frame: PixelRect(x: 10, y: 20, width: 2, height: 2), stride: 8, pixels: pixels)
            events.add(BitmapEvent(pts: pts, duration: nil, canvasSize: PixelSize(width: 640, height: 480), rects: [rect]))
        }
    }

    func flush() {}
}

// MARK: Display nodes

/// Logs its release as "node_destroy", and "node_destroy_off_main" off the main thread.
class SampleNode: @unchecked Sendable {
    // @unchecked Sendable: immutable.
    let host: ModuleHost

    init(host: ModuleHost) {
        self.host = host
    }

    deinit {
        host.count("node_destroy")
        if pthread_main_np() == 0 { host.count("node_destroy_off_main") }
    }
}

/// Makes a value on the first `prepare`, thread-safely, and refuses other devices.
final class Prepared<Value: Sendable>: Sendable {
    private let stored = Mutex<(device: UInt64, value: Value)?>(nil)

    /// Render thread: after `prepare`, so the lock is free but for a moment.
    var value: Value? { stored.withLock { $0?.value } }

    func make(for device: any MTLDevice, _ make: () throws -> Value) throws {
        if let made = stored.withLock({ $0?.device }) {
            guard made == device.registryID else { throw ModuleError(.failed, "made for another device") }
            return
        }
        let made = try make()
        stored.withLock { $0 = $0 ?? (device.registryID, made) }
    }
}

final class SampleInvertNode: SampleNode, Metal4ShaderNode, @unchecked Sendable {
    let descriptor: NodeDescriptor
    private let kernel = Metal4ComputeKernel(function: "flow_invert", textures: 2)

    init(host: ModuleHost, id: String = "\(sampleModuleID).invert") {
        descriptor = NodeDescriptor(id: id, hook: .main, isPointwise: true)
        super.init(host: host)
    }

    /// Invert.metallib in the bundle's resources; `nil` without them.
    static func library(_ host: ModuleHost) -> URL? {
        try? host.resourcesDirectory().appending(path: "Invert.metallib")
    }

    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        guard let library = Self.library(host), FileManager.default.fileExists(atPath: library.path(percentEncoded: false)) else {
            throw ModuleError(.failed, "no Invert.metallib")
        }
        return NodeTextures(output: input)
    }

    func prepare(device: any MTLDevice) throws {
        host.count("invert_prepare")
        try kernel.prepare(device: device, library: host.makeShaderLibrary(device: device))
    }

    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) {
        kernel.dispatch(encoder, size: pass.output) { table in
            table.setTexture(pass.input.texture.gpuResourceID, index: 0)
            table.setTexture(pass.output.gpuResourceID, index: 1)
        }
    }
}

/// Makes `passes` nodes that draw as invert; logs its release as "inversion_destroy".
final class SampleInversionType: NodeType, @unchecked Sendable {
    // @unchecked Sendable: immutable.
    let id = "\(sampleModuleID).inversion"
    let title = "Inversion"
    let parameters = [
        NodeParameter(name: "passes", title: "Passes", kind: .number(1...3, isInteger: true), defaultValue: .int(1)),
        NodeParameter(name: "label", title: "Label", kind: .choice(["a", "b"]), defaultValue: .string("a")),
    ]
    let host: ModuleHost

    init(host: ModuleHost) {
        self.host = host
    }

    deinit {
        host.count("inversion_destroy")
    }

    func make(_ arguments: [String: PropertyValue]) throws -> [any Metal4ShaderNode] {
        host.count("inversion_make")
        let passes = Int(arguments["passes"]?.double ?? 0)
        host.record("inversion_passes", passes)
        return (0..<passes).map { _ in SampleInvertNode(host: host, id: id) }
    }

    func update(_ nodes: [any Metal4ShaderNode], with arguments: [String: PropertyValue]) -> Bool {
        host.count("inversion_update")
        return nodes.count == Int(arguments["passes"]?.double ?? 0)
    }
}

/// Logs what Flow passes; fractions × 1000. Its `encode` logs, which allocates: only TestHost runs it.
final class SampleProbeNode: SampleNode, Metal4ShaderNode, @unchecked Sendable {
    let descriptor = NodeDescriptor(
        id: "\(sampleModuleID).probe", hook: .scaled, readsInput: false, colorSpace: .linearRGB, qualityLevels: 2,
        properties: ["com.example.strength"], bindings: ["MAIN", "NATIVE"], savedTexture: "PROBE"
    )
    private let residency = Prepared<SampleResidency>()

    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        host.count("probe_configure")
        host.record("probe_spec_width", input.size.width)
        host.record("probe_spec_height", input.size.height)
        host.record("probe_spec_offset_y", Int((input.offset.y * 1000).rounded()))
        let output = NodeSpec(size: PixelSize(width: input.size.width * 2, height: input.size.height), pixelFormat: .rgba16Float, offset: SIMD2(0.25, -0.5))
        let quarter = PixelSize(width: input.size.width / 4, height: input.size.height / 4)
        return NodeTextures(
            output: output,
            scratch: [ScratchTexture(size: quarter, format: .r16Float), ScratchTexture(size: input.size, format: .rgba32Float)],
            state: SampleProbeState(width: input.size.width)
        )
    }

    func setQuality(_ level: Int) {
        host.record("probe_quality", level)
    }

    func prepare(device: any MTLDevice) throws {
        host.count("probe_prepare")
        try residency.make(for: device) { try SampleResidency(set: device.makeResidencySet(descriptor: MTLResidencySetDescriptor())) }
    }

    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) {
        host.count("probe_encode")
        host.record("probe_textures", 1)
        host.record("probe_bindings", pass.bindings.count)
        let last = pass.scratch.count - 1
        host.record("probe_scratch", pass.scratch.count * 1000 + (last < 0 ? 0 : pass.scratch[last].width))
        host.record("probe_uniforms", pass.uniformLength)
        host.record("probe_headroom", Int((pass.headroom * 1000).rounded()))
        host.record("probe_state", (pass.state as? SampleProbeState)?.width ?? -1)
        pass.storeFrameInfo()
        // FlowFrameInfo.frame, after the float4 size and float2 textureOffset.
        host.record("probe_frame", pass.uniforms.load(fromByteOffset: 24, as: UInt32.self))
    }

    var residencySet: (any MTLResidencySet)? { residency.value?.set }
}

/// The probe's state for a plan: its input's width.
final class SampleProbeState: Sendable {
    let width: Int

    init(width: Int) {
        self.width = width
    }
}

/// A residency set, which Metal lets any thread use.
struct SampleResidency: @unchecked Sendable {
    let set: any MTLResidencySet
}

final class SampleBrokenNode: SampleNode, Metal4ShaderNode, @unchecked Sendable {
    let descriptor = NodeDescriptor(id: "\(sampleModuleID).broken", hook: .main)

    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        NodeTextures(output: input)
    }

    func prepare(device: any MTLDevice) throws {
        host.count("broken_prepare")
        throw ModuleError(.failed, "broken on purpose")
    }

    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) {}
}
