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

    /// avcC with a Main profile SPS (320×192, progressive) whose VUI signals only the chroma siting, and a PPS, so CoreMedia
    /// reads the VUI too (H.264 §7.3.2.1.1, §7.3.2.2, E.1.1).
    static func avcC(chromaSampleLocType type: Int) -> [UInt8] {
        var bits: [Bool] = []
        func u(_ value: Int, _ width: Int) {
            bits += (0..<width).reversed().map { value >> $0 & 1 == 1 }
        }
        func ue(_ value: Int) {
            let code = value + 1
            let width = Int.bitWidth - code.leadingZeroBitCount
            u(0, width - 1)
            u(code, width)
        }
        func rbsp() -> [UInt8] {
            u(1, 1) // rbsp_stop_one_bit
            u(0, (8 - bits.count % 8) % 8)
            defer { bits = [] }
            return stride(from: 0, to: bits.count, by: 8).map { start in
                bits[start..<start + 8].reduce(UInt8(0)) { $0 << 1 | ($1 ? 1 : 0) }
            }
        }
        ue(0) // seq_parameter_set_id
        ue(0) // log2_max_frame_num_minus4
        ue(0) // pic_order_cnt_type
        ue(0) // log2_max_pic_order_cnt_lsb_minus4
        ue(1) // max_num_ref_frames
        u(0, 1) // gaps_in_frame_num_value_allowed_flag
        ue(19) // pic_width_in_mbs_minus1
        ue(11) // pic_height_in_map_units_minus1
        u(0b110, 3) // frame_mbs_only_flag, direct_8x8_inference_flag, frame_cropping_flag
        u(1, 1) // vui_parameters_present_flag
        u(0, 3) // aspect_ratio_info_present_flag, overscan_info_present_flag, video_signal_type_present_flag
        u(1, 1) // chroma_loc_info_present_flag
        ue(type) // chroma_sample_loc_type_top_field
        ue(type) // chroma_sample_loc_type_bottom_field
        u(0, 5) // timing_info_present_flag through bitstream_restriction_flag
        let sps: [UInt8] = [0x67, 77, 0, 30] + rbsp()
        ue(0) // pic_parameter_set_id
        ue(0) // seq_parameter_set_id
        u(0, 2) // entropy_coding_mode_flag, bottom_field_pic_order_in_frame_present_flag
        ue(0) // num_slice_groups_minus1
        ue(0) // num_ref_idx_l0_default_active_minus1
        ue(0) // num_ref_idx_l1_default_active_minus1
        u(0, 3) // weighted_pred_flag, weighted_bipred_idc
        ue(0) // pic_init_qp_minus26: se(v) 0 codes as ue(v) 0
        ue(0) // pic_init_qs_minus26
        ue(0) // chroma_qp_index_offset
        u(0, 3) // deblocking_filter_control_present_flag, constrained_intra_pred_flag, redundant_pic_cnt_present_flag
        let pps: [UInt8] = [0x68] + rbsp()
        return [1, 77, 0, 30, 0xFF, 0xE1, 0, UInt8(sps.count)] + sps + [1, 0, UInt8(pps.count)] + pps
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

    /// The SPS's own siting, including top left, which CoreMedia reads as center.
    @Test(arguments: [
        (0, ChromaLocation.left), (1, .center), (2, .topLeft), (3, .top), (4, .bottomLeft), (5, .bottom),
    ])
    func h264ChromaSitingFromTheVUI(type: Int, expected: ChromaLocation) throws {
        let sets = try #require(ParameterSets(codec: .h264, extradata: Self.avcC(chromaSampleLocType: type)))
        #expect(sets.color.chromaLocation == expected)
        #expect(sets.size == PixelSize(width: 320, height: 192), "CoreMedia read the parameter sets")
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
