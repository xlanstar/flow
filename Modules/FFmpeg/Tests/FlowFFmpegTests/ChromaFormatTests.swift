@testable import FlowFFmpeg
import FlowMedia
import libavutil
import Testing

/// Source chroma format from configuration records and FFmpeg pixel formats.
struct ChromaFormatTests {
    /// avcC with one SPS carrying the High profile fields up to `bit_depth_chroma_minus8` (H.264 §7.3.2.1.1).
    static func avcC(profile: UInt8, chromaFormatIDC: Int, lumaDepth: Int = 8, chromaDepth: Int = 8) -> [UInt8] {
        var bits: [Bool] = []
        func ue(_ value: Int) {
            let code = value + 1
            let width = Int.bitWidth - code.leadingZeroBitCount
            bits += Array(repeating: false, count: width - 1)
            bits += (0..<width).reversed().map { code >> $0 & 1 == 1 }
        }
        ue(0) // seq_parameter_set_id
        ue(chromaFormatIDC)
        if chromaFormatIDC == 3 { bits.append(false) } // separate_colour_plane_flag
        ue(lumaDepth - 8)
        ue(chromaDepth - 8)
        bits.append(true) // rbsp_stop_one_bit
        bits += Array(repeating: false, count: (8 - bits.count % 8) % 8)
        let payload = stride(from: 0, to: bits.count, by: 8).map { start in
            bits[start..<start + 8].reduce(UInt8(0)) { $0 << 1 | ($1 ? 1 : 0) }
        }
        let sps: [UInt8] = [0x67, profile, 0, 30] + payload
        return [1, profile, 0, 30, 0xFF, 0xE1, 0, UInt8(sps.count)] + sps + [0]
    }

    /// hvcC header without parameter set arrays (ISO/IEC 14496-15 §8.3.3.1).
    static func hvcC(chromaFormatIDC: UInt8, lumaDepth: UInt8 = 8, chromaDepth: UInt8 = 8) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 23)
        bytes[0] = 1
        bytes[1] = 4 // Format range extensions
        bytes[16] = 0xFC | chromaFormatIDC
        bytes[17] = 0xF8 | (lumaDepth - 8)
        bytes[18] = 0xF8 | (chromaDepth - 8)
        bytes[21] = 0x03
        return bytes
    }

    @Test(arguments: [
        (0, ChromaFormat.monochrome, 8, Int?.none),
        (1, .yuv420, 10, 10),
        (2, .yuv422, 10, 10),
        (3, .yuv444, 8, 8),
    ])
    func h264HighProfile(idc: Int, expected: ChromaFormat, depth: Int, chromaDepth: Int?) throws {
        let sets = try #require(ParameterSets(codec: .h264, extradata: Self.avcC(profile: 100, chromaFormatIDC: idc, lumaDepth: depth, chromaDepth: depth)))
        #expect(sets.chromaFormat == expected)
        #expect(sets.bitDepth == depth)
        #expect(sets.chromaBitDepth == chromaDepth)
    }

    @Test func h264ChromaDepthCanDiffer() throws {
        let sets = try #require(ParameterSets(codec: .h264, extradata: Self.avcC(profile: 110, chromaFormatIDC: 1, lumaDepth: 10, chromaDepth: 9)))
        #expect(sets.bitDepth == 10)
        #expect(sets.chromaBitDepth == 9)
    }

    /// Main profile has no chroma fields; 4:2:0 8-bit is implied (§7.4.2.1.1), not guessed.
    @Test func h264MainProfileIs420() throws {
        let sets = try #require(ParameterSets(codec: .h264, extradata: Self.avcC(profile: 77, chromaFormatIDC: 0)))
        #expect(sets.chromaFormat == .yuv420)
        #expect(sets.chromaBitDepth == 8)
    }

    @Test func h264TruncatedSPSIsUnknown() throws {
        var record = Self.avcC(profile: 100, chromaFormatIDC: 1)
        record[7] = 4 // SPS length: header and three bytes, no chroma fields
        record = Array(record[0..<12]) + [0]
        let sets = try #require(ParameterSets(codec: .h264, extradata: record))
        #expect(sets.chromaFormat == nil)
        #expect(sets.chromaBitDepth == nil)
    }

    @Test(arguments: [
        (UInt8(0), ChromaFormat.monochrome, Int?.none),
        (1, .yuv420, 10),
        (2, .yuv422, 10),
        (3, .yuv444, 10),
    ])
    func hevc(idc: UInt8, expected: ChromaFormat, chromaDepth: Int?) throws {
        let sets = try #require(ParameterSets(codec: .hevc, extradata: Self.hvcC(chromaFormatIDC: idc, lumaDepth: 10, chromaDepth: 10)))
        #expect(sets.chromaFormat == expected)
        #expect(sets.bitDepth == 10)
        #expect(sets.chromaBitDepth == chromaDepth)
    }

    @Test(arguments: [
        (AV_PIX_FMT_YUV420P, ChromaFormat?.some(.yuv420), Int?.some(8)),
        (AV_PIX_FMT_YUV420P10LE, .yuv420, 10),
        (AV_PIX_FMT_NV12, .yuv420, 8),
        (AV_PIX_FMT_YUVA420P, .yuv420, 8),
        (AV_PIX_FMT_YUV422P, .yuv422, 8),
        (AV_PIX_FMT_YUV444P12LE, .yuv444, 12),
        (AV_PIX_FMT_YUV411P, .subsampled(log2Horizontal: 2, log2Vertical: 0), 8),
        (AV_PIX_FMT_YUV410P, .subsampled(log2Horizontal: 2, log2Vertical: 2), 8),
        (AV_PIX_FMT_YUV440P, .subsampled(log2Horizontal: 0, log2Vertical: 1), 8),
        (AV_PIX_FMT_GRAY8, .monochrome, nil),
        (AV_PIX_FMT_GRAY10LE, .monochrome, nil),
        (AV_PIX_FMT_YA8, .monochrome, nil),
        (AV_PIX_FMT_GBRP, nil, nil),
        (AV_PIX_FMT_RGB24, nil, nil),
        (AV_PIX_FMT_PAL8, nil, nil),
        (AV_PIX_FMT_BAYER_RGGB8, nil, nil),
        (AV_PIX_FMT_XYZ12LE, nil, nil),
        (AV_PIX_FMT_VIDEOTOOLBOX, nil, nil),
    ])
    func ffmpegPixelFormat(format: AVPixelFormat, expected: ChromaFormat?, chromaDepth: Int?) throws {
        let descriptor = try #require(av_pix_fmt_desc_get(format))
        let chroma = TrackMapping.chroma(descriptor.pointee)
        #expect(chroma.format == expected, "\(String(cString: descriptor.pointee.name))")
        #expect(chroma.bitDepth == chromaDepth)
    }

    /// Unsignaled chroma siting takes the codec's default, as libavcodec's decoders do; a signaled one stays.
    @Test(arguments: [
        (CodecID.mpeg1Video, ChromaFormat.yuv420, ChromaLocation.center),
        (.mpeg2Video, .yuv420, .left),
        (.mpeg2Video, .yuv422, .topLeft),
        (.mpeg2Video, .yuv444, .topLeft),
        (.mpeg4, .yuv420, .left),
        (.h264, .yuv420, .left),
        (.hevc, .yuv420, .left),
        (.hevc, .yuv422, .unspecified),
        (.vp9, .yuv420, .unspecified),
        (.av1, .yuv420, .unspecified),
    ])
    func defaultChromaLocation(_ codec: CodecID, _ chroma: ChromaFormat, _ location: ChromaLocation) {
        let format = VideoFormat(codec: codec, chromaFormat: chroma, chromaBitDepth: 8, size: PixelSize(width: 320, height: 180))
        #expect(CodecSampling.fillingChromaLocation(format).color.chromaLocation == location)
        var signaled = format
        signaled.color.chromaLocation = .bottom
        #expect(CodecSampling.fillingChromaLocation(signaled).color.chromaLocation == .bottom)
    }
}
