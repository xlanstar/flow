import FlowMedia
import libavcodec

extension CodecID {
    static let vp8 = CodecID("vp8")
    static let mpeg1Video = CodecID("mpeg1video")
    static let mpeg2Video = CodecID("mpeg2video")
    static let mpeg4 = CodecID("mpeg4")
}

/// Chroma format of codecs without a configuration record Flow parses for it: what the specification fixes, or what the
/// MPEG-2 sequence extension says, from `extradata` or the first keyframe. All are 8-bit.
enum CodecSampling {
    static func chromaFormat(_ codec: CodecID, profile: Int?, extradata: [UInt8]) -> ChromaFormat? {
        switch codec {
        // RFC 6386 §9.2 and ISO/IEC 11172-2 have 4:2:0 only.
        case .vp8, .mpeg1Video: .yuv420
        // ISO/IEC 14496-2 profiles but the studio ones code 4:2:0 only.
        case .mpeg4 where profile != Int(AV_PROFILE_MPEG4_SIMPLE_STUDIO): .yuv420
        case .mpeg2Video: MPEG2Header.chromaFormat(extradata)
        default: nil
        }
    }

    /// Where the codec sites chroma when neither container nor bitstream says, as libavcodec's decoders take it: H.264
    /// and HEVC infer `chroma_sample_loc_type` 0 (left) for 4:2:0; MPEG-2 (ISO/IEC 13818-2) sites 4:2:0 left and
    /// 4:2:2 / 4:4:4 top left, MPEG-1 (ISO/IEC 11172-2) center, and MPEG-4 Part 2 left. VP8, VP9, and AV1 have no
    /// default.
    static func chromaLocation(_ codec: CodecID, chroma: ChromaFormat?) -> ChromaLocation {
        switch codec {
        case .mpeg1Video: .center
        case .mpeg2Video where chroma == .yuv420: .left
        case .mpeg2Video where chroma == .yuv422 || chroma == .yuv444: .topLeft
        case .mpeg4: .left
        case .h264 where chroma == .yuv420, .hevc where chroma == .yuv420: .left
        default: .unspecified
        }
    }

    /// `format` with the codec's chroma location if it has none.
    static func fillingChromaLocation(_ format: VideoFormat) -> VideoFormat {
        guard format.color.chromaLocation == .unspecified else { return format }
        var format = format
        format.color.chromaLocation = chromaLocation(format.codec, chroma: format.chromaFormat)
        return format
    }
}
