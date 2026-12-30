// The Swift example of SDK/conformance/SPEC.md, written with FlowModuleSDK, for FlowExternalTests; its nodes are
// SDKNodes.swift's. Tests build both with swiftc into a .flowmodule bundle, the SDK linked statically as authors' builds
// do, and read what SPEC.md records through flow_test_counter and flow_test_text, as for SyntheticModule.c.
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

/// The id its components' ids start with.
let moduleID = "com.example.sdk"

// MARK: Counters

private let counters = Mutex<[String: Int64]>([:])
/// Addresses of C strings, never freed.
private let texts = Mutex<[String: UInt]>([:])
private let destroyed = Atomic<Bool>(false)

/// Also counts in "used_after_destroy" an event after FlowModule.destroy.
func count(_ name: String) {
    let late = destroyed.load(ordering: .relaxed)
    counters.withLock {
        $0[name, default: 0] += 1
        if late { $0["used_after_destroy", default: 0] += 1 }
    }
}

func store(_ name: String, _ value: Int64) {
    counters.withLock { $0[name] = value }
}

func store(_ name: String, text: String) {
    let copy = UInt(bitPattern: strdup(text))
    texts.withLock { $0[name] = copy }
}

@_cdecl("flow_test_counter")
public func flowTestCounter(_ name: UnsafePointer<CChar>) -> Int64 {
    let name = String(cString: name)
    if let slot = Recorded.names.firstIndex(of: name) { return recorded[slot] }
    return counters.withLock { $0[name] ?? 0 }
}

@_cdecl("flow_test_text")
public func flowTestText(_ name: UnsafePointer<CChar>) -> UnsafePointer<CChar> {
    let address = texts.withLock { $0[String(cString: name)] } ?? UInt(bitPattern: strdup(""))
    // swiftlint:disable:next force_unwrapping - strdup's result.
    return UnsafePointer(bitPattern: address)!
}

@_cdecl("flow_test_register_again")
public func flowTestRegisterAgain() -> Int32 {
    registerAgain { try $0.register(SDKDemuxerFactory(id: "\(moduleID).late")) }
}

@_cdecl("flow_test_register_node_again")
public func flowTestRegisterNodeAgain() -> Int32 {
    registerAgain { try $0.register(SDKProbeNode(id: "\(moduleID).late")) }
}

/// Registers through the registry of the last activation, as a module that kept it would; the result.
private func registerAgain(_ register: @MainActor (ComponentRegistry) throws -> Void) -> Int32 {
    MainActor.assumeIsolated {
        guard let registry = keptRegistry else { return -1 }
        do {
            try register(registry)
            return 0
        } catch {
            return (error as? ModuleError)?.code.rawValue ?? -1
        }
    }
}

@MainActor private var keptRegistry: ComponentRegistry?

// MARK: Module

final class SDKModule: FlowModule {
    static let uses: Set<Capability> = Capability.all.union(["x-unknown-to-flow"])
    nonisolated(unsafe) static var host: ModuleHost?

    init(host: ModuleHost) throws {
        store("host_capabilities", Int64(host.capabilities.count))
        store("module_id", text: host.moduleID)
        guard host.capabilities.contains(.mediaDemuxer) else { throw ModuleError(.incompatible, "Flow lacks media.demuxer") }
        Self.host = host
    }

    deinit {
        count("module_destroy")
        destroyed.store(true, ordering: .relaxed)
    }

    func activate(_ components: ComponentRegistry) throws {
        count("activate")
        keptRegistry = components
        let host = Self.host
        host?.log(.default, "synthetic module activated")
        if let directory = try? host?.storageDirectory() { store("storage", text: directory.path(percentEncoded: false)) }
        if let library = try? host?.resourcesDirectory().appending(path: "Invert.metallib") {
            store("library", text: library.path(percentEncoded: false))
        }
        registered("source") { try components.register(SDKSourceFactory()) }
        registered("demuxer") { try components.register(SDKDemuxerFactory(id: "\(moduleID).demuxer")) }
        registered("video") { try components.register(SDKVideoDecoderFactory()) }
        registered("audio") { try components.register(SDKAudioDecoderFactory()) }
        registered("subtitle") { try components.register(SDKSubtitleDecoderFactory()) }
        registered("strength") {
            try components.register(PropertyDescriptor(
                name: "\(moduleID).strength",
                kind: .double(default: 40, range: 0...100),
                savable: true,
                summary: "Strength of the example's nodes, 0 ... 100 (clamped)."
            ))
        }
        if let host {
            registered("inversion") { try components.register(SDKInversionType(host: host)) }
            registered("frame_inversion") { try components.register(SDKFrameInversionType(host: host)) }
            registered("frame_blend") { try components.register(SDKFrameBlendType(host: host)) }
            registered("invert") { try components.register(SDKInvertNode(host: host)) }
        }
        registered("probe") { try components.register(SDKProbeNode(id: "\(moduleID).probe")) }
        if let host { registered("sampler") { try components.register(SDKSamplerNode(host: host)) } }
        registered("broken") { try components.register(SDKBrokenNode()) }
    }

    func deactivate() { count("deactivate") }

    /// Stores the code `register_<name>` failed with, or 0.
    private func registered(_ name: String, _ register: () throws -> Void) {
        do {
            try register()
            store("register_\(name)", 0)
        } catch {
            store("register_\(name)", Int64((error as? ModuleError)?.code.rawValue ?? -1))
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
    let id = "\(moduleID).source"
    let schemes: Set<String> = ["test", "TEST2"]

    func open(_ url: URL) throws -> SDKSource {
        guard url.absoluteString != "test://fail" else { throw ModuleError(.failed, "cannot open \(url.absoluteString)") }
        return SDKSource(url: url)
    }
}

final class SDKSource: MediaSource {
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

/// The packet count per track of synthetic media in `source`; `nil` for other media.
private func header(_ source: HostMediaSource) -> Int? {
    var bytes = [UInt8](repeating: 0, count: 9)
    guard let length = try? bytes.withUnsafeMutableBytes({ try source.read(into: $0, at: 0) }), length == 9,
          bytes[0..<8].elementsEqual("FLOWTEST".utf8)
    else { return nil }
    return Int(bytes[8])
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
        guard let packets = header(source) else { throw ModuleError(.failed, "not synthetic media") }
        let url = source.url.absoluteString
        if url == "test://opener" { use(opener) }
        // swiftlint:disable:next force_unwrapping - Set by the entry point, before any demuxer.
        return SDKDemuxer(packetsPerTrack: packets, broken: url == "test://broken", shared: url == "test://static", host: SDKModule.host!)
    }

    /// test://opener: opens test://media and test://fail through the opener, as a playlist would its segments.
    private func use(_ opener: MediaOpener) {
        let media = URL(string: "test://media")!, failing = URL(string: "test://fail")!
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
    // Freed in deinit; written only by the demuxer, before Flow reads them.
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
    static let assHeader = "[Script Info]\nScriptType: v4.00+\n"

    let tracks: [Track] = [
        Track(
            index: 0,
            format: .video(VideoFormat(
                codec: "flowtest", codecTag: 0x6674_7374, profile: 1, bitDepth: 8, chromaFormat: .yuv420, chromaBitDepth: 8,
                size: PixelSize(width: 64, height: 48),
                color: ColorInfo(primaries: 9, transfer: 16, matrix: 9, range: .full, chromaLocation: 2),
                hdr: HDRMetadata(
                    displayPrimaries: [SIMD2(0.708, 0.292), SIMD2(0.170, 0.797), SIMD2(0.131, 0.046), SIMD2(0.3127, 0.3290)],
                    displayLuminance: 0.005...1000, maxCLL: 1000, maxFALL: 400
                ),
                geometry: FrameGeometry(rotation: 90, mirrored: true, pixelAspectRatio: Rational(4, 3)),
                frameRate: Rational(25, 1), reorderDepth: 1, extradata: [1, 2, 3, 4]
            )),
            duration: MediaTime(value: 1, timescale: 1), isDefault: true, language: "en", title: "Synthetic"
        ),
        Track(
            index: 1,
            format: .audio(AudioFormat(
                codec: "flowtest-pcm", sampleRate: 48_000, channelCount: 2, channelMask: 3, blockAlign: 8, extradata: [1, 2, 3, 4]
            )),
            duration: MediaTime(value: 1, timescale: 1)
        ),
        Track(
            index: 2,
            format: .subtitle(SubtitleFormat(codec: "flowtest-ass", size: PixelSize(width: 640, height: 480), extradata: Array(assHeader.utf8))),
            duration: MediaTime(value: 1, timescale: 1)
        ),
    ]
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
        count("demuxer_cancel")
    }
}

// MARK: Video decoder

final class SDKVideoDecoderFactory: CountedFactory, VideoDecoderFactory, @unchecked Sendable {
    let id = "\(moduleID).video"

    func support(for format: VideoFormat, accepting: Set<VideoPixelFormat>) -> DecoderSupport {
        guard ["flowtest", "flowtest-bad"].contains(format.codec) else { return .none(reason: "only flowtest") }
        return accepting.contains(.nv12) ? .software : .none(reason: "NV12 is not accepted")
    }

    func make(_ configuration: VideoDecoderConfiguration, sink: FrameSink) throws -> SDKVideoDecoder {
        guard configuration.accepting.contains(.nv12) else { throw ModuleError(.failed, "NV12 is not accepted") }
        store("held_frames", Int64(configuration.heldFrames))
        if configuration.background { count("background") }
        // flowtest-bad: BGRA, a layout the display never accepts, which Flow refuses.
        let output = configuration.format.codec == "flowtest-bad" ? VideoPixelFormat(rawValue: kCVPixelFormatType_32BGRA) : .nv12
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
        CVPixelBufferLockBaseAddress(buffer, [])
        CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.storeBytes(of: first, as: UInt8.self)
        CVPixelBufferUnlockBaseAddress(buffer, [])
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
    let id = "\(moduleID).audio"

    func support(for format: AudioFormat) -> DecoderSupport {
        format.codec == "flowtest-pcm" ? .software : .none(reason: "only flowtest-pcm")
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
    let id = "\(moduleID).subtitle"

    func support(for format: SubtitleFormat) -> DecoderSupport {
        ["flowtest-ass", "flowtest-bitmap"].contains(format.codec) ? .software : .none(reason: "only flowtest-ass and flowtest-bitmap")
    }

    func make(_ format: SubtitleFormat) throws -> SDKSubtitleDecoder {
        SDKSubtitleDecoder(kind: format.codec == "flowtest-bitmap" ? .bitmap : .ass)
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

    var assHeader: String? { kind == .ass ? SDKDemuxer.assHeader : nil }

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
