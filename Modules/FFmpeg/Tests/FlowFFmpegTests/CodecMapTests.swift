@testable import FlowFFmpeg
import FlowMedia
import libavcodec
import Testing

struct CodecMapTests {
    /// The names of `CodecID`'s constants are FFmpeg's descriptor names.
    @Test(arguments: [
        (CodecID.h264, AV_CODEC_ID_H264), (.hevc, AV_CODEC_ID_HEVC), (.av1, AV_CODEC_ID_AV1), (.vp9, AV_CODEC_ID_VP9),
        (.prores, AV_CODEC_ID_PRORES), (.aac, AV_CODEC_ID_AAC), (.mp3, AV_CODEC_ID_MP3), (.alac, AV_CODEC_ID_ALAC),
        (.flac, AV_CODEC_ID_FLAC), (.opus, AV_CODEC_ID_OPUS), (.ac3, AV_CODEC_ID_AC3), (.eac3, AV_CODEC_ID_EAC3),
        (.movText, AV_CODEC_ID_MOV_TEXT), (.subrip, AV_CODEC_ID_SUBRIP), (.webvtt, AV_CODEC_ID_WEBVTT), (.ass, AV_CODEC_ID_ASS),
        (.pgs, AV_CODEC_ID_HDMV_PGS_SUBTITLE), (.dvdSubtitle, AV_CODEC_ID_DVD_SUBTITLE),
        (.pcmU8, AV_CODEC_ID_PCM_U8), (.pcmS8, AV_CODEC_ID_PCM_S8),
        (.pcmS16LE, AV_CODEC_ID_PCM_S16LE), (.pcmS16BE, AV_CODEC_ID_PCM_S16BE),
        (.pcmS24LE, AV_CODEC_ID_PCM_S24LE), (.pcmS24BE, AV_CODEC_ID_PCM_S24BE),
        (.pcmS32LE, AV_CODEC_ID_PCM_S32LE), (.pcmS32BE, AV_CODEC_ID_PCM_S32BE),
        (.pcmF32LE, AV_CODEC_ID_PCM_F32LE), (.pcmF32BE, AV_CODEC_ID_PCM_F32BE),
        (.pcmF64LE, AV_CODEC_ID_PCM_F64LE), (.pcmF64BE, AV_CODEC_ID_PCM_F64BE),
    ])
    func constantsMatchFFmpeg(codec: CodecID, id: AVCodecID) {
        #expect(CodecID(id) == codec)
        #expect(codec.avCodecID == id)
    }

    /// Codecs without a constant keep their identity.
    @Test func otherCodecsKeepTheirName() {
        #expect(CodecID(AV_CODEC_ID_DTS) == CodecID("dts"))
        #expect(CodecID("dts").avCodecID == AV_CODEC_ID_DTS)
    }

    @Test func unknown() {
        #expect(CodecID(AV_CODEC_ID_NONE) == .unknown)
        #expect(CodecID(AVCodecID(rawValue: 0x7FFF_0000)) == .unknown)
        #expect(CodecID.unknown.avCodecID == AV_CODEC_ID_NONE)
        #expect(CodecID("no_such_codec").avCodecID == AV_CODEC_ID_NONE)
    }

    /// Every decoder `scripts/build-ffmpeg.sh` enables has a factory that takes its `CodecID`, so the build and
    /// docs/codecs.md stay in sync with the factories.
    @Test func everyBuiltDecoderHasAFactory() {
        var state: UnsafeMutableRawPointer?
        while let codec = av_codec_iterate(&state) {
            guard av_codec_is_decoder(codec) != 0 else { continue }
            let id = CodecID(codec.pointee.id)
            #expect(id != .unknown, "\(String(cString: codec.pointee.name))")
            let decoders = [FFmpegVideoDecoder.decoder(for: id), FFmpegAudioDecoder.decoder(for: id), FFmpegSubtitleDecoder.decoder(for: id)]
            #expect(decoders.contains { $0 != nil }, "\(id)")
        }
    }
}
