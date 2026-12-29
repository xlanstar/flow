import CoreVideo
import FlowMedia
import FlowModuleAPI
import Foundation
import libavcodec
import libavutil

/// libavcodec video decoding in software, VideoToolbox's fallback (docs/architecture/engine.md#decoding). Codecs are the
/// decoders `scripts/build-ffmpeg.sh` enables (docs/codecs.md#video).
struct FFmpegVideoDecoderFactory: VideoDecoderFactory {
    var id: String { "ffmpeg-video" }

    /// `.software` when this build has a decoder for the codec and `accepting` has the layout it decodes to; `.none`
    /// with the reason otherwise.
    func support(for format: VideoFormat, accepting: Set<VideoPixelFormat>) -> DecoderSupport {
        do {
            _ = try FFmpegVideoDecoder.outputFormat(for: format, accepting: accepting)
            return .software
        } catch .unsupported(let reason) {
            return .none(reason: reason)
        } catch {
            return .none(reason: error.description)
        }
    }

    func make(_ format: VideoFormat, accepting: Set<VideoPixelFormat>, heldFrames: Int, sink: any FrameSink) throws -> any VideoDecoder {
        LibAV.installLog
        return try FFmpegVideoDecoder(
            format: format, outputFormat: FFmpegVideoDecoder.outputFormat(for: format, accepting: accepting), heldFrames: heldFrames, sink: sink
        )
    }

    /// One thread: thumbnails decode single keyframes.
    func makeBackground(_ format: VideoFormat, accepting: Set<VideoPixelFormat>, heldFrames: Int, sink: any FrameSink) throws -> any VideoDecoder {
        LibAV.installLog
        return try FFmpegVideoDecoder(
            format: format, outputFormat: FFmpegVideoDecoder.outputFormat(for: format, accepting: accepting), heldFrames: heldFrames,
            sink: sink, threads: 1
        )
    }
}

/// Every method after `init` runs on the Video decode thread, the only caller of libavcodec; its frame threads call
/// `get_buffer2` (`SurfacePool`). Synchronous: frames come out within `decode` and `drain`.
final class FFmpegVideoDecoder: VideoDecoder {
    let outputFormat: VideoPixelFormat
    /// libavcodec writes the layout `outputFormat` names; nothing converts it.
    let outputIsNative = true
    let outputDelay: Int
    private let sink: any FrameSink
    private let context: CodecContext
    private let surfaces: SurfacePool
    private let scratch: ScratchPacket
    private let frame: UnsafeMutablePointer<AVFrame>
    private let color: ColorInfo
    private let geometry: FrameGeometry
    /// The stream is declared progressive (`VideoFormat.fieldOrder`).
    private let isProgressive: Bool
    /// Packet timing by sequence number; `AVPacket.opaque` carries the number to the frame (`AV_CODEC_FLAG_COPY_OPAQUE`),
    /// so frames keep the container's exact times.
    private let timeline: PacketTimeline

    /// Frame threads for playback. Each one past the first delays output by a frame and keeps a buffer; 6 decode 4K
    /// 10-bit HEVC at about 200 fps on an M4 Max, past 4K60 with room, so more would only add delay and memory.
    static let playbackThreads: Int32 = 6

    /// Control plane. `outputFormat` from `outputFormat(for:accepting:)`; `heldFrames` from the core
    /// (`VideoDecoderFactory.make`).
    init(
        format: VideoFormat,
        outputFormat: VideoPixelFormat,
        heldFrames: Int,
        sink: any FrameSink,
        threads: Int32 = playbackThreads
    ) throws(FFmpegError) {
        guard let decoder = Self.decoder(for: format.codec) else { throw .unsupported("no \(format.codec) decoder") }
        self.outputFormat = outputFormat
        self.sink = sink
        color = format.color
        geometry = format.geometry
        isProgressive = format.fieldOrder == .progressive
        timeline = PacketTimeline(frameRate: format.frameRate)
        let threadCount = min(threads, Int32(ProcessInfo.processInfo.activeProcessorCount))
        outputDelay = Int(threadCount) - 1 + Self.reorderDepth(format.codec)
        surfaces = try SurfacePool(
            layout: outputFormat,
            range: format.color.range,
            size: format.size,
            codec: decoder,
            surfaces: Self.references(format.codec) + Int(threadCount) + heldFrames
        )
        context = try CodecContext(decoder, extradata: format.extradata, opaque: surfaces) { codec in
            codec.pointee.width = Int32(format.size.width)
            codec.pointee.height = Int32(format.size.height)
            codec.pointee.thread_count = threadCount
            codec.pointee.thread_type = FF_THREAD_FRAME | FF_THREAD_SLICE
            codec.pointee.flags |= AV_CODEC_FLAG_COPY_OPAQUE
            codec.pointee.get_buffer2 = SurfacePool.getBuffer
        }
        scratch = try ScratchPacket()
        guard let frame = av_frame_alloc() else { throw .outOfMemory }
        self.frame = frame
    }

    deinit {
        var frame: UnsafeMutablePointer<AVFrame>? = frame
        av_frame_free(&frame)
    }

    /// The decoder for `codec`; only those that take `get_buffer2` (`AV_CODEC_CAP_DR1`).
    static func decoder(for codec: CodecID) -> UnsafePointer<AVCodec>? {
        guard let decoder = CodecContext.decoder(for: codec, type: AVMEDIA_TYPE_VIDEO),
              decoder.pointee.capabilities & AV_CODEC_CAP_DR1 != 0 else { return nil }
        return decoder
    }

    /// Buffers the codec keeps for reference; with one being decoded per frame thread and the core's `heldFrames`, the
    /// most alive at once.
    static func references(_ codec: CodecID) -> Int {
        switch codec {
        // Decoded picture buffer.
        case .h264, .hevc: 16
        case .vp9: 8
        default: 3
        }
    }

    /// Frames libavcodec may hold for display order besides frame threading: H.264's `MAX_DELAYED_PIC_COUNT` (its
    /// reorder buffer grows when a stream lies about it) and HEVC's DPB less the current picture, rounded up; one B-frame
    /// for MPEG-1/2/4 (`has_b_frames`); none for VP8 and VP9, which output in decode order.
    static func reorderDepth(_ codec: CodecID) -> Int {
        switch codec {
        case .vp8, .vp9: 0
        case .mpeg1Video, .mpeg2Video, .mpeg4: 1
        default: 16
        }
    }

    /// The layout libavcodec decodes `format` to, if `accepting` has it. libavcodec's software decoders write planar
    /// Y'CbCr with samples in the low bits, and luma alone for 4:0:0, except H.264, which fills neutral chroma; RGB as
    /// planar G, B, R. H.264 stops at 10 bits: no encoder at hand makes a 12-bit sample to verify it with.
    static func outputFormat(for format: VideoFormat, accepting: Set<VideoPixelFormat>) throws(FFmpegError) -> VideoPixelFormat {
        guard decoder(for: format.codec) != nil else { throw .unsupported("no \(format.codec) decoder") }
        guard !format.size.isEmpty else { throw .unsupported("unknown picture size") }
        if format.codec == .h264, format.bitDepth > 10 { throw .unsupported("H.264 above 10-bit is not supported") }
        if format.isRGB {
            guard let layout = VideoPixelFormat(planar: nil, bitDepth: format.bitDepth, colorModel: .rgb), accepting.contains(layout) else {
                throw .unsupported("no accepted layout for \(format.bitDepth)-bit RGB")
            }
            return layout
        }
        guard let chroma = format.chromaFormat else { throw .unsupported("unknown chroma format") }
        let monochrome = chroma == .monochrome && format.codec != .h264
        let subsampling = chroma == .monochrome ? ChromaSubsampling.yuv420 : ChromaSubsampling(chroma)
        guard let subsampling else { throw .unsupported("\(chroma) is not supported") }
        if chroma != .monochrome, format.chromaBitDepth != format.bitDepth {
            throw .unsupported("chroma bit depth \(format.chromaBitDepth.map(String.init) ?? "unknown") differs from luma \(format.bitDepth)")
        }
        let depth = format.bitDepth
        let layout = VideoPixelFormat(planar: monochrome ? nil : subsampling, bitDepth: depth)
        guard let layout, accepting.contains(layout) else {
            throw .unsupported("no accepted layout for \(depth)-bit \(chroma)")
        }
        return layout
    }

    func decode(_ packet: Packet) throws {
        let codec = context.pointer
        try scratch.send(packet, referenced: true) { scratch in
            scratch.pointee.opaque = UnsafeMutableRawPointer(bitPattern: timeline.stamp(packet))
            var code = avcodec_send_packet(codec, scratch)
            if code == LibAV.again {
                try receiveFrames()
                code = avcodec_send_packet(codec, scratch)
            }
            try checkSurfaces()
            guard code >= 0 else {
                try LibAV.skipUnlessFatal(code, "avcodec_send_packet")
                return
            }
            try receiveFrames()
        }
    }

    func drain() throws {
        let codec = context.pointer
        let code = avcodec_send_packet(codec, nil)
        guard code >= 0 || code == LibAV.eof else { throw FFmpegError.call("avcodec_send_packet", code) }
        try receiveFrames()
    }

    func flush() {
        context.flush()
        timeline.flush()
    }

    // MARK: Output

    private func receiveFrames() throws {
        let codec = context.pointer
        while true {
            let code = avcodec_receive_frame(codec, frame)
            if code == LibAV.again || code == LibAV.eof { return }
            guard code >= 0 else {
                try checkSurfaces()
                try LibAV.skipUnlessFatal(code, "avcodec_receive_frame")
                continue
            }
            defer { av_frame_unref(frame) }
            try push(frame)
        }
    }

    private func push(_ frame: UnsafeMutablePointer<AVFrame>) throws {
        guard let buffer = SurfacePool.pixelBuffer(of: frame) else { throw FFmpegError.unsupported("frame outside the surface pool") }
        // Cropping on the left or top, or a picture size other than the track's, would need a buffer of another size.
        let size = surfaces.pictureSize
        guard Int(frame.pointee.width) == size.width, Int(frame.pointee.height) == size.height,
              UnsafeMutableRawPointer(frame.pointee.data.0) == CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else {
            throw FFmpegError.unsupported("picture \(frame.pointee.width)×\(frame.pointee.height) is not the track's \(size.width)×\(size.height)")
        }
        let timing = timeline.timing(Int(bitPattern: frame.pointee.opaque))
        // libavcodec's guess for frames without the packet's time.
        let time = timeline.frame(timing, decoderPTS: LibAV.time(frame.pointee.best_effort_timestamp, LibAV.nanoseconds))
        sink.push(VideoFrame(
            pixelBuffer: buffer,
            pts: time.pts,
            duration: time.duration,
            color: color,
            geometry: geometry,
            generation: time.generation,
            fields: Self.fields(of: frame.pointee, isProgressive: isProgressive)
        ))
    }

    /// libavcodec's interlacing flags and `repeat_pict`. A frame-coded H.264 frame whose `pic_struct` shows it as two
    /// fields is interlaced to libavcodec when the previous frame was, which frame threads see differently; in a stream
    /// declared progressive it is not.
    static func fields(of frame: AVFrame, isProgressive: Bool) -> FrameFields {
        let order: FieldOrder = if isProgressive || frame.flags & AV_FRAME_FLAG_INTERLACED == 0 {
            .progressive
        } else {
            frame.flags & AV_FRAME_FLAG_TOP_FIELD_FIRST != 0 ? .topFieldFirst : .bottomFieldFirst
        }
        return FrameFields(order: order, repeatedFields: UInt8(clamping: frame.repeat_pict))
    }

    /// Throws for a buffer `SurfacePool` refused: decoding cannot go on without one.
    private func checkSurfaces() throws(FFmpegError) {
        switch surfaces.failure {
        case .none: return
        case .pixelFormat: throw .unsupported("libavcodec switched away from \(outputFormat)")
        case .size: throw .unsupported("picture larger than the track's \(surfaces.pictureSize.width)×\(surfaces.pictureSize.height)")
        case .exhausted: throw .unsupported("surface pool exhausted")
        case .allocation: throw .outOfMemory
        }
    }
}
