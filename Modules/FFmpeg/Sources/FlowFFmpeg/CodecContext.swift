import FlowMedia
import FlowModuleAPI
import libavcodec
import libavutil

/// An opened libavcodec decoder for one track, shared by the video, audio, and subtitle decoders: finds the decoder,
/// sets extradata and `pkt_timebase`, and opens it. Freed with the owner.
final class CodecContext {
    let pointer: UnsafeMutablePointer<AVCodecContext>
    /// `AVCodecContext.opaque` for callbacks; released after the context is freed, so it outlives libavcodec's threads.
    private let opaque: AnyObject?

    /// The decoder for `codec` of media type `type` in this build; `nil` if none.
    static func decoder(for codec: CodecID, type: AVMediaType) -> UnsafePointer<AVCodec>? {
        guard codec != .unknown, let decoder = avcodec_find_decoder(codec.avCodecID), decoder.pointee.type == type else { return nil }
        return decoder
    }

    /// Control plane. Packet times go in as nanoseconds (`ScratchPacket`), so frame timestamps come out in nanoseconds.
    /// `configure` sets the codec's own fields before it opens.
    init(
        _ decoder: UnsafePointer<AVCodec>,
        extradata: [UInt8],
        opaque: AnyObject? = nil,
        configure: (UnsafeMutablePointer<AVCodecContext>) -> Void
    ) throws(FFmpegError) {
        self.opaque = opaque
        guard let context = avcodec_alloc_context3(decoder) else { throw .outOfMemory }
        pointer = context
        context.pointee.pkt_timebase = LibAV.nanoseconds
        context.pointee.opaque = opaque.map { Unmanaged.passUnretained($0).toOpaque() }
        configure(context)
        if !extradata.isEmpty {
            // libavcodec frees it with the context.
            guard let copy = av_mallocz(extradata.count + Int(AV_INPUT_BUFFER_PADDING_SIZE)) else { throw .outOfMemory }
            copy.copyMemory(from: extradata, byteCount: extradata.count)
            context.pointee.extradata = copy.assumingMemoryBound(to: UInt8.self)
            context.pointee.extradata_size = Int32(extradata.count)
        }
        let code = avcodec_open2(context, decoder, nil)
        guard code >= 0 else { throw .call("avcodec_open2", code) }
    }

    deinit {
        var context: UnsafeMutablePointer<AVCodecContext>? = pointer
        avcodec_free_context(&context)
    }

    /// Decoding thread.
    func flush() {
        avcodec_flush_buffers(pointer)
    }
}

/// The `AVPacket` a decoder sends a `Packet` through: allocated once, pointed at each packet's bytes without copying
/// (docs/architecture/engine.md#zero-copy).
final class ScratchPacket {
    let pointer: UnsafeMutablePointer<AVPacket>

    /// Control plane.
    init() throws(FFmpegError) {
        guard let pointer = av_packet_alloc() else { throw .outOfMemory }
        self.pointer = pointer
    }

    deinit {
        var packet: UnsafeMutablePointer<AVPacket>? = pointer
        av_packet_free(&packet)
    }

    /// Decoding thread. Lends `packet` as the scratch packet to `body`, then clears it.
    ///
    /// - Parameter referenced: Gives libavcodec a buffer reference that keeps `packet.owner` alive, for decoders that
    ///   hold on to packets (audio with frame threading or delay); without it the bytes are only lent for `body`, which
    ///   suffices for text subtitle decoders and muxers.
    @inline(__always)
    func send<Result>(
        _ packet: Packet,
        referenced: Bool,
        _ body: (UnsafeMutablePointer<AVPacket>) throws -> Result
    ) throws -> Result {
        let borrowed: Bool
        do {
            borrowed = try fill(from: packet, referenced: referenced)
        } catch {
            av_packet_unref(pointer)
            throw error
        }
        defer {
            if borrowed { pointer.pointee.buf = nil }
            av_packet_unref(pointer)
        }
        return try body(pointer)
    }

    /// Points the scratch packet at `packet`'s bytes and copies its timing and trim into libavcodec's fields. Returns true
    /// if `buf` is borrowed from the owner and must be cleared before `av_packet_unref`; on throw, nothing is borrowed.
    private func fill(from packet: Packet, referenced: Bool) throws(FFmpegError) -> Bool {
        let scratch = pointer
        let data = packet.bytes.baseAddress.map { UnsafeMutablePointer(mutating: $0.assumingMemoryBound(to: UInt8.self)) }
        scratch.pointee.data = data
        scratch.pointee.size = Int32(packet.bytes.count)
        scratch.pointee.pts = packet.pts?.nanoseconds ?? LibAV.noPTS
        scratch.pointee.dts = packet.dts?.nanoseconds ?? LibAV.noPTS
        scratch.pointee.duration = packet.duration?.nanoseconds ?? 0
        if packet.isDiscardable { scratch.pointee.flags |= AV_PKT_FLAG_DISCARD }
        if packet.trim != .none {
            // AV_PKT_DATA_SKIP_SAMPLES: u32le dropped from the start, u32le from the end, u8 reasons (none).
            guard let side = av_packet_new_side_data(scratch, AV_PKT_DATA_SKIP_SAMPLES, 10) else { throw .outOfMemory }
            let raw = UnsafeMutableRawPointer(side)
            raw.storeBytes(of: UInt32(clamping: packet.trim.start).littleEndian, as: UInt32.self)
            raw.storeBytes(of: UInt32(clamping: packet.trim.end).littleEndian, toByteOffset: 4, as: UInt32.self)
            raw.storeBytes(of: UInt16(0), toByteOffset: 8, as: UInt16.self)
        }
        let isPadded = packet.padding >= AV_INPUT_BUFFER_PADDING_SIZE
        guard referenced else {
            // Text subtitle decoders and muxers do not copy it, but may read past the end.
            if data != nil, !isPadded {
                let code = av_packet_make_refcounted(scratch)
                guard code >= 0 else { throw .call("av_packet_make_refcounted", code) }
            }
            return false
        }
        // Without enough padding the packet is not refcounted, so libavcodec copies it into a padded buffer.
        guard let data, isPadded else { return false }
        if let owner = packet.owner as? FFmpegBuffer {
            let buffer = owner.buffer
            assert(
                buffer.pointee.data.map { data >= $0 && data + packet.bytes.count <= $0 + buffer.pointee.size } ?? false,
                "bytes lie inside the owner's buffer"
            )
            // avcodec_send_packet takes its own reference, so lending ours avoids av_buffer_create's two allocations.
            // Saves allocations only; the output must match other owners' (docs/architecture/packages.md#c-libraries).
            scratch.pointee.buf = buffer
            return true
        }
        // Zero-copy: libavcodec references the bytes; the buffer keeps `owner` alive until libavcodec lets go.
        let owner = Unmanaged.passRetained(packet.owner as AnyObject)
        let buffer = av_buffer_create(data, packet.bytes.count, { opaque, _ in
            guard let opaque else { return }
            Unmanaged<AnyObject>.fromOpaque(opaque).release()
        }, owner.toOpaque(), Int32(AV_BUFFER_FLAG_READONLY))
        guard let buffer else {
            owner.release()
            throw .outOfMemory
        }
        scratch.pointee.buf = buffer
        return false
    }
}
