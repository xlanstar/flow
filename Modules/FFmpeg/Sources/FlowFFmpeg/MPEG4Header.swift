import FlowMedia

/// The picture size in an MPEG-4 Part 2 video object layer header (ISO/IEC 14496-2 §6.2.3). libavformat's MP4 demuxer
/// clears the size for libavcodec to set, which Flow does not let it do (no `avformat_find_stream_info`).
enum MPEG4Header {
    /// From the first rectangular video object layer in `extradata`; `nil` without one.
    static func size(_ extradata: [UInt8]) -> PixelSize? {
        extradata.withUnsafeBytes { bytes in
            // video_object_layer_start_code: 0x00000120 to 0x0000012F.
            for offset in StartCodes(bytes) where offset + 1 < bytes.count && bytes[offset] & 0xF0 == 0x20 {
                var bits = BitReader(Array(bytes[(offset + 1)...]))
                return size(&bits)
            }
            return nil
        }
    }

    private static func size(_ bits: inout BitReader) -> PixelSize? {
        _ = bits.read(9) // random_accessible_vol, video_object_type_indication
        if bits.bit() == 1 { _ = bits.read(7) } // video_object_layer_verid, video_object_layer_priority
        if bits.read(4) == 15 { _ = bits.read(16) } // aspect_ratio_info, extended PAR
        if bits.bit() == 1 { // vol_control_parameters
            _ = bits.read(3) // chroma_format, low_delay
            if bits.bit() == 1 { _ = bits.read(79) } // vbv_parameters
        }
        // Rectangular only: other shapes carry no size.
        guard bits.read(2) == 0 else { return nil }
        // Markers around vop_time_increment_resolution.
        guard bits.bit() == 1, let resolution = bits.read(16), resolution > 0, bits.bit() == 1 else { return nil }
        if bits.bit() == 1 { // fixed_vop_rate, then fixed_vop_time_increment
            _ = bits.read(max(1, Int.bitWidth - (resolution - 1).leadingZeroBitCount))
        }
        guard bits.bit() == 1, let width = bits.read(13), bits.bit() == 1, let height = bits.read(13), bits.bit() == 1,
              width > 0, height > 0 else { return nil }
        return PixelSize(width: width, height: height)
    }
}
