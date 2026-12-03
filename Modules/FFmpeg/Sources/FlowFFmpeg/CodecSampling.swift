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
}
