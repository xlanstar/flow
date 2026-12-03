import FlowMedia
import libavcodec
import libavutil

/// A picture's place in display order: its POC within an epoch. Each IDR (H.264) or IRAP (HEVC) picture starts an epoch,
/// since POC may restart there; epochs grow in decode order.
struct DisplayOrder: Comparable, Sendable {
    var epoch: Int
    var poc: Int32

    static func < (lhs: DisplayOrder, rhs: DisplayOrder) -> Bool {
        (lhs.epoch, lhs.poc) < (rhs.epoch, rhs.poc)
    }
}

/// Each packet's `DisplayOrder` from FFmpeg's H.264 / HEVC parser. Video decode thread only.
final class PictureOrderParser {
    private let parser: UnsafeMutablePointer<AVCodecParserContext>
    private let context: UnsafeMutablePointer<AVCodecContext>
    private let isHEVC: Bool
    private let lengthSize: Int
    /// The parameter sets and the start of the first slice of a packet, followed by FFmpeg's zeroed padding: the parser
    /// reads only those, and the packet need not be padded.
    private var scratch: UnsafeMutableRawBufferPointer
    private var epoch = 0

    /// Enough for the slice header up to the POC and, in H.264, the memory management operations (FFmpeg reads 1000).
    private static let sliceHead = 1024
    private static let padding = Int(AV_INPUT_BUFFER_PADDING_SIZE)

    /// Control plane. Throws for codecs other than H.264 / HEVC and records other than avcC / hvcC.
    init(_ format: VideoFormat) throws {
        let bytes = format.extradata
        isHEVC = format.codec == .hevc
        let header = isHEVC ? 21 : 4
        guard format.codec == .h264 || isHEVC, bytes.count > header, bytes[0] == 1 else { throw Unsupported("no avcC / hvcC record") }
        lengthSize = Int(bytes[header] & 0x03) + 1
        guard let parser = av_parser_init(isHEVC ? AV_CODEC_ID_HEVC : AV_CODEC_ID_H264), let context = avcodec_alloc_context3(nil),
              let extradata = av_mallocz(bytes.count + Self.padding)
        else { throw Unsupported("no FFmpeg parser for \(format.codec)") }
        parser.pointee.flags |= PARSER_FLAG_COMPLETE_FRAMES
        // Freed with the context. The parser reads parameter sets and the NAL length size from it.
        extradata.copyMemory(from: bytes, byteCount: bytes.count)
        context.pointee.extradata = extradata.assumingMemoryBound(to: UInt8.self)
        context.pointee.extradata_size = Int32(bytes.count)
        self.parser = parser
        self.context = context
        scratch = .allocate(byteCount: 4096 + Self.padding, alignment: 16)
    }

    deinit {
        av_parser_close(parser)
        var context: UnsafeMutablePointer<AVCodecContext>? = context
        avcodec_free_context(&context)
        scratch.deallocate()
    }

    /// Advances the parser's POC state, so every packet goes through here in decode order. A packet without a parsable
    /// slice starts an epoch: it keeps its decode-order place.
    func order(of packet: UnsafeRawBufferPointer) -> DisplayOrder {
        guard let (length, startsEpoch) = copyHead(of: packet), let base = scratch.baseAddress else {
            epoch += 1
            return DisplayOrder(epoch: epoch, poc: 0)
        }
        if startsEpoch { epoch += 1 }
        var output: UnsafeMutablePointer<UInt8>?
        var outputSize: Int32 = 0
        // Unchanged when the parser finds no slice.
        parser.pointee.output_picture_number = .min
        _ = av_parser_parse2(
            parser, context, &output, &outputSize, base.assumingMemoryBound(to: UInt8.self), Int32(length), Self.noTimestamp,
            Self.noTimestamp, 0
        )
        let poc = parser.pointee.output_picture_number
        guard poc != .min else {
            epoch += 1
            return DisplayOrder(epoch: epoch, poc: 0)
        }
        return DisplayOrder(epoch: epoch, poc: poc)
    }

    /// `AV_NOPTS_VALUE`.
    private static let noTimestamp = Int64.min

    /// Copies parameter sets and the head of the first slice into `scratch`; `nil` without a slice. `startsEpoch` for
    /// an IDR (H.264 type 5) or IRAP (HEVC types 16–23) slice.
    private func copyHead(of packet: UnsafeRawBufferPointer) -> (length: Int, startsEpoch: Bool)? {
        var offset = 0
        var length = 0
        while offset + lengthSize <= packet.count {
            var size = 0
            for index in offset..<(offset + lengthSize) { size = size << 8 | Int(packet[index]) }
            let start = offset + lengthSize
            guard size > 0, size <= packet.count - start else { return nil }
            offset = start + size
            let header = packet[start]
            // HEVC enhancement layers (nuh_layer_id > 0) do not order the base layer's pictures.
            if isHEVC, size < 2 || header & 1 != 0 || packet[start + 1] >> 3 != 0 { continue }
            let type = isHEVC ? Int(header >> 1 & 0x3F) : Int(header & 0x1F)
            let isSlice = isHEVC ? type < 32 : (1...5).contains(type)
            let isParameterSet = isHEVC ? (32...34).contains(type) : type == 7 || type == 8
            guard isSlice || isParameterSet else { continue }
            let kept = isSlice ? min(size, Self.sliceHead) : size
            reserve(length + lengthSize + kept)
            for index in 0..<lengthSize {
                scratch[length + index] = UInt8(truncatingIfNeeded: kept >> (8 * (lengthSize - 1 - index)))
            }
            length += lengthSize
            UnsafeMutableRawBufferPointer(rebasing: scratch[length..<(length + kept)])
                .copyMemory(from: UnsafeRawBufferPointer(rebasing: packet[start..<(start + kept)]))
            length += kept
            guard isSlice else { continue }
            _ = UnsafeMutableRawBufferPointer(rebasing: scratch[length..<(length + Self.padding)])
                .initializeMemory(as: UInt8.self, repeating: 0)
            return (length, isHEVC ? (16...23).contains(type) : type == 5)
        }
        return nil
    }

    /// Grows `scratch` for `count` bytes plus padding; only for unusually large parameter sets.
    private func reserve(_ count: Int) {
        guard count + Self.padding > scratch.count else { return }
        let grown = UnsafeMutableRawBufferPointer.allocate(byteCount: (count + Self.padding) * 2, alignment: 16)
        grown.copyMemory(from: UnsafeRawBufferPointer(scratch))
        scratch.deallocate()
        scratch = grown
    }
}
