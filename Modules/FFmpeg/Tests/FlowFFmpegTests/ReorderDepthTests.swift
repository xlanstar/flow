@testable import FlowFFmpeg
import FlowMedia
import FlowTestSupport
import Testing

/// `VideoFormat.reorderDepth` from the SPS in avcC / hvcC records (`ParameterSets`).
struct ReorderDepthTests {
    /// MP4 and MOV records, and those made from in-band parameter sets (MPEG-TS, AVI, FLV).
    @Test(arguments: [
        Fixture.h264AAC, .h264Gray, .hevc10AAC, .hevcYUV444, .hevcBPyramid, .h264AACTS, .h264MP3AVI, .h264AACFLV, .hevc10HDR10M2TS,
    ])
    func demuxedFromTheSPS(_ fixture: Fixture) throws {
        let demuxer = try FFmpegDemuxer(source: fixture.source(), opener: NoMediaOpener())
        let track = try #require(demuxer.tracks.first { if case .video = $0.format { true } else { false } })
        guard case .video(let format) = track.format else { throw UnexpectedTrack() }
        #expect(format.reorderDepth == 2)
    }

    /// Main, level 1.2, 320×192 without VUI: MaxDpbMbs 2376 / 240 macroblocks.
    @Test func inferredFromTheLevel() {
        #expect(Self.depth(avcC: [Self.h264SPS(profile: 77, level: 12)]) == 9)
        #expect(Self.depth(avcC: [Self.h264SPS(profile: 77, level: 0)]) == 16, "Unknown level: the DPB's upper bound")
    }

    @Test func noneWithPOCType2() {
        #expect(Self.depth(avcC: [Self.h264SPS(profile: 66, level: 10, pocType: 2)]) == 0)
        #expect(Self.depth(avcC: [Self.h264SPS(profile: 66, level: 10)]) == 1)
    }

    /// High 10 Intra is High 10 with `constraint_set3_flag`.
    @Test func noneForIntraProfiles() {
        #expect(Self.depth(avcC: [Self.h264SPS(profile: 110, constraints: 0x10, level: 12)]) == 0)
        #expect(Self.depth(avcC: [Self.h264SPS(profile: 110, level: 12)]) == 9)
    }

    @Test func largestOverTheRecord() {
        let sps = [Self.h264SPS(profile: 77, level: 12, pocType: 2), Self.h264SPS(profile: 77, level: 12)]
        #expect(Self.depth(avcC: sps) == 9)
    }

    /// The highest sub-layer's, whether or not every sub-layer is listed; SPS of other layers do not count.
    @Test func hevcHighestSubLayer() {
        #expect(Self.depth(hvcC: [Self.hevcSPS(ordering: [(4, 0), (4, 1), (4, 3)])]) == 3)
        #expect(Self.depth(hvcC: [Self.hevcSPS(ordering: [(4, 2)])]) == 2)
        #expect(Self.depth(hvcC: [Self.hevcSPS(ordering: [(4, 2)], layer: 1)]) == nil)
    }

    @Test func malformedRecords() throws {
        #expect(ParameterSets(codec: .hevc, extradata: [1]) == nil, "No SPS")
        var record = Self.avcC([Self.h264SPS(profile: 77, level: 12)])
        record[7] = 6 // SPS length: the header and two bytes of fields.
        let sets = try #require(ParameterSets(codec: .h264, extradata: Array(record[0..<14]) + [0]))
        #expect(sets.reorderDepth == nil)
    }

    // MARK: Records

    private static func depth(avcC sps: [[UInt8]]) -> Int? {
        ParameterSets(codec: .h264, extradata: avcC(sps))?.reorderDepth
    }

    private static func depth(hvcC sps: [[UInt8]]) -> Int? {
        ParameterSets(codec: .hevc, extradata: hvcC(sps))?.reorderDepth
    }

    /// ISO/IEC 14496-15 §5.3.3.1, without PPS.
    private static func avcC(_ sps: [[UInt8]]) -> [UInt8] {
        [1, sps[0][1], sps[0][2], sps[0][3], 0xFF, 0xE0 | UInt8(sps.count)] + sps.flatMap { [0, UInt8($0.count)] + $0 } + [0]
    }

    /// ISO/IEC 14496-15 §8.3.3.1 with one SPS array.
    private static func hvcC(_ sps: [[UInt8]]) -> [UInt8] {
        var header = ChromaFormatTests.hvcC(chromaFormatIDC: 1)
        header[22] = 1
        return header + [33, 0, UInt8(sps.count)] + sps.flatMap { [0, UInt8($0.count)] + $0 }
    }

    // MARK: SPS

    /// H.264 §7.3.2.1.1 for 320×192 progressive, POC type 0 or 2, without VUI.
    private static func h264SPS(profile: UInt8, constraints: UInt8 = 0, level: UInt8, pocType: Int = 0) -> [UInt8] {
        var bits = Bits()
        bits.ue(0) // seq_parameter_set_id
        if profile == 110 {
            bits.ue(1) // chroma_format_idc
            bits.ue(2) // bit_depth_luma_minus8
            bits.ue(2) // bit_depth_chroma_minus8
            bits.u(0, 2) // qpprime_y_zero_transform_bypass_flag, seq_scaling_matrix_present_flag
        }
        bits.ue(0) // log2_max_frame_num_minus4
        bits.ue(pocType)
        if pocType == 0 { bits.ue(0) } // log2_max_pic_order_cnt_lsb_minus4
        bits.ue(1) // max_num_ref_frames
        bits.u(0, 1) // gaps_in_frame_num_value_allowed_flag
        bits.ue(19) // pic_width_in_mbs_minus1
        bits.ue(11) // pic_height_in_map_units_minus1
        bits.u(0b110, 3) // frame_mbs_only_flag, direct_8x8_inference_flag, frame_cropping_flag
        bits.u(0, 1) // vui_parameters_present_flag
        return [0x67, profile, constraints, level] + bits.bytes
    }

    /// H.265 §7.3.2.2.1 through the sub-layer ordering info: (`sps_max_dec_pic_buffering_minus1`,
    /// `sps_max_num_reorder_pics`) of each listed sub-layer, all of them or the highest only.
    private static func hevcSPS(ordering: [(buffering: Int, reorder: Int)], layer: UInt8 = 0) -> [UInt8] {
        let subLayers = 2
        var bits = Bits()
        bits.u(0, 4) // sps_video_parameter_set_id
        bits.u(subLayers, 3) // sps_max_sub_layers_minus1
        bits.u(1, 1) // sps_temporal_id_nesting_flag
        // General profile tier level: Main, level 3.
        bits.u(1, 8)
        bits.u(0x6000_0000, 32)
        bits.u(0x90, 8)
        bits.u(0, 40)
        bits.u(90, 8)
        bits.u(0, 2 * subLayers + 2 * (8 - subLayers)) // No sub-layer profile or level; reserved bits.
        bits.ue(0) // sps_seq_parameter_set_id
        bits.ue(1) // chroma_format_idc
        bits.ue(64) // pic_width_in_luma_samples
        bits.ue(64) // pic_height_in_luma_samples
        bits.u(0, 1) // conformance_window_flag
        bits.ue(0) // bit_depth_luma_minus8
        bits.ue(0) // bit_depth_chroma_minus8
        bits.ue(4) // log2_max_pic_order_cnt_lsb_minus4
        bits.u(ordering.count > 1 ? 1 : 0, 1) // sps_sub_layer_ordering_info_present_flag
        for (buffering, reorder) in ordering {
            bits.ue(buffering)
            bits.ue(reorder)
            bits.ue(0) // sps_max_latency_increase_plus1
        }
        return [33 << 1 | layer >> 5, layer << 3 | 1] + bits.bytes
    }
}

/// MSB-first fields, closed by `rbsp_stop_one_bit` and zero-padded to whole bytes.
private struct Bits {
    private var bits: [Bool] = []

    mutating func u(_ value: Int, _ width: Int) {
        bits += (0..<width).reversed().map { value >> $0 & 1 == 1 }
    }

    /// `ue(v)`.
    mutating func ue(_ value: Int) {
        let width = Int.bitWidth - (value + 1).leadingZeroBitCount
        u(0, width - 1)
        u(value + 1, width)
    }

    var bytes: [UInt8] {
        var all = bits + [true]
        all += Array(repeating: false, count: (8 - all.count % 8) % 8)
        return stride(from: 0, to: all.count, by: 8).map { start in
            all[start..<start + 8].reduce(UInt8(0)) { $0 << 1 | ($1 ? 1 : 0) }
        }
    }
}
