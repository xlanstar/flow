import CoreVideo
import dav1d
import FlowDiagnostics
import FlowMedia
import FlowModuleAPI
import Foundation
import os

/// AV1 decoding with dav1d in software (docs/architecture/engine.md#decoding).
struct Dav1dVideoDecoderFactory: VideoDecoderFactory {
    var id: String { "dav1d" }

    /// `.software` for AV1 when `accepting` has the layout dav1d decodes it to; `.none` with the reason otherwise.
    func support(for format: VideoFormat, accepting: Set<VideoPixelFormat>) -> DecoderSupport {
        do {
            _ = try Dav1dVideoDecoder.outputFormat(for: format, accepting: accepting)
            return .software
        } catch {
            return .none(reason: error.reason)
        }
    }

    func make(_ format: VideoFormat, accepting: Set<VideoPixelFormat>, heldFrames: Int, sink: any FrameSink) throws -> any VideoDecoder {
        try Dav1dVideoDecoder(
            format: format, outputFormat: Dav1dVideoDecoder.outputFormat(for: format, accepting: accepting), heldFrames: heldFrames,
            sink: sink, mode: .playback
        )
    }

    func makeBackground(_ format: VideoFormat, accepting: Set<VideoPixelFormat>, heldFrames: Int, sink: any FrameSink) throws -> any VideoDecoder {
        try Dav1dVideoDecoder(
            format: format, outputFormat: Dav1dVideoDecoder.outputFormat(for: format, accepting: accepting), heldFrames: heldFrames,
            sink: sink, mode: .thumbnail
        )
    }
}

/// Every method after `init` runs on the Video decode thread, the only caller of dav1d's API; dav1d's own threads call
/// `PicturePool`'s release. Synchronous: frames come out within `decode` and `drain`.
final class Dav1dVideoDecoder: VideoDecoder {
    /// Playback decodes on several threads with film grain; thumbnails on one, without grain.
    enum Mode {
        case playback
        case thumbnail
    }

    let outputFormat: VideoPixelFormat
    /// dav1d writes the layout `outputFormat` names; nothing converts it.
    let outputIsNative = true
    let outputDelay: Int
    private let sink: any FrameSink
    private let context: OpaquePointer
    private let pictures: PicturePool
    // Unchecked below: only the Video decode thread touches them after `init`, and a dynamic check would cost every
    // packet.
    /// Reused for every `dav1d_get_picture`.
    @exclusivity(unchecked) private var picture = Dav1dPicture()
    /// Packet facts by sequence number; dav1d carries the number from `Dav1dData.m` to the picture decoded from it.
    private let timeline: PacketTimeline
    private let color: ColorInfo
    private let geometry: FrameGeometry

    /// Threads for playback. On an M4 Max, 8 decode 4K60 10-bit at about 280 fps against 300 for 16, in the same CPU
    /// time; fewer threads also mean fewer frame contexts, so less delay and memory.
    static let playbackThreads = 8
    /// Reference frames AV1 keeps (`NUM_REF_FRAMES`).
    static let references = 8

    /// Control plane. `outputFormat` from `outputFormat(for:accepting:)`; `heldFrames` from the core
    /// (`VideoDecoderFactory.make`).
    init(format: VideoFormat, outputFormat: VideoPixelFormat, heldFrames: Int, sink: any FrameSink, mode: Mode) throws(Dav1dError) {
        self.outputFormat = outputFormat
        self.sink = sink
        color = format.color
        geometry = format.geometry
        timeline = PacketTimeline(frameRate: format.frameRate)

        var settings = Dav1dSettings()
        dav1d_default_settings(&settings)
        switch mode {
        case .playback:
            settings.n_threads = Int32(min(Self.playbackThreads, ProcessInfo.processInfo.activeProcessorCount))
        case .thumbnail:
            settings.n_threads = 1
            settings.max_frame_delay = 1
            settings.apply_grain = 0
        }
        // The highest spatial layer only, as a player shows it.
        settings.all_layers = 0
        let delay = Int(dav1d_get_frame_delay(&settings))
        guard delay > 0 else { throw .call("dav1d_get_frame_delay", code: Int32(delay)) }
        outputDelay = delay
        // Being decoded or waiting for output per frame context, the output picture and its film grain copy, and the
        // core's.
        pictures = try PicturePool(
            layout: outputFormat, range: format.color.range, size: format.size, surfaces: Self.references + delay + 2 + heldFrames
        )
        settings.allocator = pictures.allocator
        var context: OpaquePointer?
        let opened = dav1d_open(&context, &settings)
        guard opened >= 0, let context else { throw .call("dav1d_open", code: opened) }
        self.context = context
    }

    deinit {
        // Joins dav1d's threads and releases every picture, so the pool outlives them.
        var context: OpaquePointer? = context
        dav1d_close(&context)
    }

    /// The layout dav1d decodes `format` to, if `accepting` has it. dav1d writes planar Y'CbCr with samples in the low
    /// bits, and luma alone for 4:0:0; RGB, 4:4:4 with the identity matrix, as planes in G, B, R order.
    static func outputFormat(for format: VideoFormat, accepting: Set<VideoPixelFormat>) throws(Dav1dError) -> VideoPixelFormat {
        guard format.codec == .av1 else { throw .unsupported("\(format.codec) is not supported") }
        guard !format.size.isEmpty else { throw .unsupported("unknown picture size") }
        if format.isRGB {
            let layout = VideoPixelFormat(planar: nil, bitDepth: format.bitDepth, colorModel: .rgb)
            guard let layout, PicturePool.dav1dLayout(layout) != nil, accepting.contains(layout) else {
                throw .unsupported("no accepted layout for \(format.bitDepth)-bit RGB")
            }
            return layout
        }
        guard let chroma = format.chromaFormat else { throw .unsupported("unknown chroma format") }
        let monochrome = chroma == .monochrome
        let subsampling = monochrome ? nil : ChromaSubsampling(chroma)
        guard monochrome || subsampling != nil else { throw .unsupported("\(chroma) is not supported") }
        let depth = format.bitDepth
        let layout = VideoPixelFormat(planar: subsampling, bitDepth: depth)
        guard let layout, PicturePool.dav1dLayout(layout) != nil, accepting.contains(layout) else {
            throw .unsupported("no accepted layout for \(depth)-bit \(chroma)")
        }
        return layout
    }

    func decode(_ packet: Packet) throws {
        guard let bytes = packet.bytes.baseAddress, !packet.bytes.isEmpty else { return }
        var data = Dav1dData()
        // Zero-copy: dav1d reads the packet's bytes, kept alive by its owner until dav1d lets go, on any of its threads.
        let owner = Unmanaged<AnyObject>.passRetained(packet.owner)
        let wrapped = dav1d_data_wrap(
            &data, bytes.assumingMemoryBound(to: UInt8.self), packet.bytes.count, Self.releaseData, owner.toOpaque()
        )
        guard wrapped == 0 else {
            owner.release()
            throw Dav1dError.call("dav1d_data_wrap", code: wrapped)
        }
        // Unreferences what dav1d did not take when this throws; nothing once sent.
        defer { dav1d_data_unref(&data) }
        data.m.timestamp = Int64(timeline.stamp(packet))
        // dav1d's loop: a second `dav1d_get_picture` in a row would wait for the oldest frame context, so one per send.
        repeat {
            let sent = dav1d_send_data(context, &data)
            try checkPictures()
            if sent < 0, sent != Self.again {
                try Self.skipUnlessFatal(sent, "dav1d_send_data")
                // The corrupt packet ends here, but a picture before it may be ready. Asking for one also keeps `drain`
                // working: dav1d drains only from the second `dav1d_get_picture` in a row.
                dav1d_data_unref(&data)
            }
            try receivePicture()
        } while data.sz > 0
    }

    func drain() throws {
        while try receivePicture() {}
    }

    func flush() {
        dav1d_flush(context)
        timeline.flush()
    }

    // MARK: Output

    /// `DAV1D_ERR(EAGAIN)`.
    private static let again = -EAGAIN

    // Cold: keeps the error path out of the per-packet loop.
    /// A corrupt packet costs its output, not the track (as in ffmpeg without `-xerror`); only running out of memory is
    /// fatal.
    @inline(never)
    private static func skipUnlessFatal(_ code: Int32, _ function: String) throws(Dav1dError) {
        guard code != -ENOMEM else { throw .call(function, code: code) }
        dav1dLog.publish(.default, "\(function) failed (\(code)); skipping")
    }

    /// `dav1d_data_wrap`'s free callback: dav1d let go of the packet.
    private static let releaseData: @convention(c) (UnsafePointer<UInt8>?, UnsafeMutableRawPointer?) -> Void = { _, cookie in
        guard let cookie else { return }
        Unmanaged<AnyObject>.fromOpaque(cookie).release()
    }

    /// Takes one picture if dav1d has one; `false` when it needs more data.
    @discardableResult
    private func receivePicture() throws -> Bool {
        let code = dav1d_get_picture(context, &picture)
        try checkPictures()
        if code == Self.again { return false }
        guard code >= 0 else {
            try Self.skipUnlessFatal(code, "dav1d_get_picture")
            return true
        }
        defer { dav1d_picture_unref(&picture) }
        try push(picture)
        return true
    }

    private func push(_ picture: Dav1dPicture) throws(Dav1dError) {
        guard let buffer = PicturePool.pixelBuffer(of: picture) else { throw .unsupported("picture outside the pool") }
        let timing = timeline.timing(Int(truncatingIfNeeded: picture.m.timestamp))
        if timing?.isDiscardable == true { return }
        let frame = timeline.frame(timing)
        sink.push(VideoFrame(
            pixelBuffer: buffer,
            pts: frame.pts,
            duration: frame.duration,
            color: color,
            geometry: geometry,
            generation: frame.generation
        ))
    }

    /// Throws for a picture `PicturePool` refused: decoding cannot go on without one.
    private func checkPictures() throws(Dav1dError) {
        let size = pictures.pictureSize
        switch pictures.failure {
        case .none: return
        case .layout: throw .unsupported("dav1d switched away from \(outputFormat)")
        case .size: throw .unsupported("picture size is not the track's \(size.width)×\(size.height)")
        case .exhausted: throw .unsupported("surface pool exhausted")
        case .allocation: throw .outOfMemory
        }
    }
}

/// Error from dav1d or the buffers it decodes into.
enum Dav1dError: Error, Sendable, Equatable, CustomStringConvertible {
    /// A dav1d call failed with a negative POSIX code.
    case call(String, code: Int32)
    case unsupported(String)
    case outOfMemory

    var description: String {
        switch self {
        case .call(let function, let code): "\(function) failed (\(code))"
        case .unsupported(let message): "unsupported: \(message)"
        case .outOfMemory: "out of memory"
        }
    }

    /// For `DecoderSupport.none`.
    var reason: String {
        switch self {
        case .unsupported(let message): message
        default: description
        }
    }
}

let dav1dLog = FlowLog.logger(module: "FlowDav1d")
