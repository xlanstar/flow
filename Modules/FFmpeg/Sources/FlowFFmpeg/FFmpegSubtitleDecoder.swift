import FlowMedia
import FlowModuleAPI
import libavcodec
import libavutil
import os

/// libavcodec text subtitles to ASS events (docs/architecture/subtitles.md); codecs are the decoders
/// `scripts/build-ffmpeg.sh` enables (docs/codecs.md#subtitles). Bitmap subtitles are not decoded.
struct FFmpegSubtitleDecoderFactory: SubtitleDecoderFactory {
    var id: String { "ffmpeg-subtitle" }

    func support(for format: SubtitleFormat) -> DecoderSupport {
        FFmpegSubtitleDecoder.decoder(for: format.codec) != nil ? .software : .none(reason: "no \(format.codec) decoder")
    }

    func make(_ format: SubtitleFormat) throws -> any SubtitleDecoder {
        LibAV.installLog
        return try FFmpegSubtitleDecoder(format: format)
    }
}

/// Every method after `init` runs on the Subtitle thread. libavcodec emits Matroska event lines, which `ASSEvent.line`
/// carries unchanged.
final class FFmpegSubtitleDecoder: SubtitleDecoder {
    let assHeader: String?
    private let context: CodecContext
    private let scratch: ScratchPacket

    var kind: SubtitleKind { .ass }

    /// A text subtitle decoder of this build.
    static func decoder(for codec: CodecID) -> UnsafePointer<AVCodec>? {
        guard let decoder = CodecContext.decoder(for: codec, type: AVMEDIA_TYPE_SUBTITLE),
              let descriptor = avcodec_descriptor_get(decoder.pointee.id), descriptor.pointee.props & AV_CODEC_PROP_TEXT_SUB != 0
        else { return nil }
        return decoder
    }

    /// Control plane.
    init(format: SubtitleFormat) throws(FFmpegError) {
        guard let decoder = Self.decoder(for: format.codec) else { throw .unsupported("no text subtitle decoder for \(format.codec)") }
        // tx3g's extradata is its sample description: default style and colors, which become the ASS header.
        let context = try CodecContext(decoder, extradata: format.extradata) { codec in
            if let size = format.size {
                codec.pointee.width = Int32(size.width)
                codec.pointee.height = Int32(size.height)
            }
        }
        self.context = context
        scratch = try ScratchPacket()
        let codec = context.pointer
        assHeader = codec.pointee.subtitle_header.map {
            String(decoding: UnsafeBufferPointer(start: $0, count: Int(codec.pointee.subtitle_header_size)), as: UTF8.self)
        }
    }

    func decode(_ packet: Packet, into events: inout [SubtitleEvent]) throws {
        let codec = context.pointer
        guard !packet.bytes.isEmpty else { return }
        // Text decoders read only `size` bytes, so the packet is lent without a buffer reference.
        try scratch.send(packet, referenced: false) { scratch in try decode(packet, scratch, codec, into: &events) }
    }

    private func decode(
        _ packet: Packet,
        _ scratch: UnsafeMutablePointer<AVPacket>,
        _ codec: UnsafeMutablePointer<AVCodecContext>,
        into events: inout [SubtitleEvent]
    ) throws {
        var subtitle = AVSubtitle()
        var got: Int32 = 0
        let code = avcodec_decode_subtitle2(codec, &subtitle, &got, scratch)
        guard code >= 0 else {
            try LibAV.skipUnlessFatal(code, "avcodec_decode_subtitle2")
            return
        }
        guard got != 0 else { return }
        defer { avsubtitle_free(&subtitle) }
        guard let start = packet.pts else { return }
        let (pts, duration) = Self.timing(subtitle, start: start, packetDuration: packet.duration)
        for index in 0..<Int(subtitle.num_rects) {
            guard let rect = subtitle.rects[index], rect.pointee.type == SUBTITLE_ASS, let line = rect.pointee.ass else { continue }
            events.append(.ass(ASSEvent(pts: pts, duration: duration, line: String(cString: line))))
        }
    }

    func flush() {
        context.flush()
    }

    /// The display times are milliseconds after the packet's; an end of `UInt32.max` lasts until the next event.
    private static func timing(_ subtitle: AVSubtitle, start: MediaTime, packetDuration: MediaTime?) -> (MediaTime, MediaTime?) {
        let begin = start + MediaTime(value: Int64(subtitle.start_display_time), timescale: 1000)
        let end = subtitle.end_display_time
        guard end != UInt32.max else { return (begin, nil) }
        guard end > subtitle.start_display_time else { return (begin, packetDuration) }
        return (begin, MediaTime(value: Int64(end - subtitle.start_display_time), timescale: 1000))
    }
}
