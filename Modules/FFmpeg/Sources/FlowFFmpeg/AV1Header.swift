import FlowMedia

/// What an AV1 track's format needs from the bitstream: the sequence header OBU (AV1 §5.5) and the HDR metadata OBUs
/// (§5.8.3, §5.8.4), from a keyframe's temporal unit or the av1C record (AV1-ISOBMFF §2.3), whose first four bytes alone
/// give profile, level, bit depth, and subsampling.
struct AV1Header: Equatable {
    var profile: Int
    var level: Int
    var bitDepth: Int
    /// `nil` for RGB: 4:4:4 with the identity matrix.
    var chromaFormat: ChromaFormat?
    var color = ColorInfo()
    /// Whether `color` comes from a sequence header, not the record alone.
    var hasColor = false
    /// Largest frame size; `nil` from the record alone.
    var size: PixelSize?
    var hdr: HDRMetadata?

    // MARK: av1C

    /// From the av1C record: its header, then the sequence header and metadata among its OBUs, if any.
    init?(record: [UInt8]) {
        // marker 1, version 1.
        guard record.count >= 4, record[0] == 0x81 else { return nil }
        let flags = Int(record[2])
        let monochrome = flags >> 4 & 1 == 1
        profile = Int(record[1] >> 5)
        level = Int(record[1] & 0x1F)
        bitDepth = flags >> 6 & 1 == 0 ? 8 : flags >> 5 & 1 == 1 ? 12 : 10
        chromaFormat = monochrome ? .monochrome : .subsampled(log2Horizontal: flags >> 3 & 1, log2Vertical: flags >> 2 & 1)
        if !monochrome, flags >> 3 & 1 == 1, flags >> 2 & 1 == 1 { color.chromaLocation = Self.chromaLocation(flags & 3) }
        let units = record.withUnsafeBytes { Self.parse(UnsafeRawBufferPointer(rebasing: $0[4...])) }
        if let header = units.sequenceHeader { self = header }
        hdr = units.hdr
    }

    // MARK: OBUs

    /// From a temporal unit's OBUs (low overhead bitstream format, §5.2); `nil` without a sequence header.
    init?(obus: UnsafeRawBufferPointer) {
        let units = Self.parse(obus)
        guard let header = units.sequenceHeader else { return nil }
        self = header
        hdr = units.hdr
    }

    private enum OBUType {
        static let sequenceHeader = 1
        static let metadata = 5
    }

    /// The first sequence header and the HDR metadata among `bytes`' OBUs; stops at the first malformed one.
    private static func parse(_ bytes: UnsafeRawBufferPointer) -> (sequenceHeader: AV1Header?, hdr: HDRMetadata?) {
        var header: AV1Header?
        var hdr = HDRMetadata()
        var offset = 0
        while offset < bytes.count {
            let first = bytes[offset]
            guard first & 0x80 == 0 else { break }
            let type = Int(first >> 3 & 0x0F)
            let hasExtension = first & 0x04 != 0
            let hasSize = first & 0x02 != 0
            offset += hasExtension ? 2 : 1
            var size = bytes.count - offset
            if hasSize {
                guard let (value, length) = leb128(bytes, at: offset) else { break }
                offset += length
                size = value
            }
            guard size >= 0, offset + size <= bytes.count else { break }
            let payload = Array(bytes[offset..<(offset + size)])
            offset += size
            switch type {
            case OBUType.sequenceHeader where header == nil: header = AV1Header(sequenceHeader: payload)
            case OBUType.metadata: metadata(payload, into: &hdr)
            default: break
            }
        }
        return (header, hdr.isEmpty ? nil : hdr)
    }

    /// `leb128()` (§4.10.5) at `offset`: the value and its length in bytes.
    private static func leb128(_ bytes: UnsafeRawBufferPointer, at offset: Int) -> (Int, Int)? {
        var value = 0
        for index in 0..<8 where offset + index < bytes.count {
            let byte = bytes[offset + index]
            value |= Int(byte & 0x7F) << (7 * index)
            if byte & 0x80 == 0 { return (value, index + 1) }
        }
        return nil
    }

    /// `metadata_obu()` of types HDR_CLL (1) and HDR_MDCV (2); others are ignored.
    private static func metadata(_ payload: [UInt8], into hdr: inout HDRMetadata) {
        guard let type = payload.first, type & 0x80 == 0 else { return }
        var bits = BitReader(payload, position: 8)
        switch type {
        case 1:
            guard let cll = bits.read(16), let fall = bits.read(16) else { return }
            (hdr.maxCLL, hdr.maxFALL) = (cll, fall)
        case 2:
            // Red, green, blue, then white, each 0.16 fixed point; luminance 24.8 and 18.14.
            var points: [SIMD2<Double>] = []
            for _ in 0..<4 {
                guard let x = bits.read(16), let y = bits.read(16) else { return }
                points.append(SIMD2(Double(x), Double(y)) / 65_536)
            }
            guard let maximum = bits.read(32), let minimum = bits.read(32) else { return }
            hdr.displayPrimaries = points
            hdr.displayLuminance = Double(minimum) / 16_384...max(Double(maximum) / 256, Double(minimum) / 16_384)
        default:
            break
        }
    }

    // MARK: Sequence header

    /// `sequence_header_obu()` up to `color_config()`; `nil` if truncated.
    init?(sequenceHeader payload: [UInt8]) {
        var bits = BitReader(payload)
        guard let profile = bits.read(3), bits.read(1) != nil, let reduced = bits.read(1) else { return nil }
        let level = reduced == 1 ? bits.read(5) : Self.skipOperatingPoints(&bits)
        guard let level, let size = Self.skipToColorConfig(&bits, reduced: reduced == 1) else { return nil }
        // color_config()
        guard let highBitDepth = bits.read(1) else { return nil }
        var bitDepth = highBitDepth == 1 ? 10 : 8
        if profile == 2, highBitDepth == 1 {
            guard let twelveBit = bits.read(1) else { return nil }
            bitDepth = twelveBit == 1 ? 12 : 10
        }
        guard let (color, chromaFormat) = Self.colorConfig(&bits, profile: profile, bitDepth: bitDepth) else { return nil }
        (self.profile, self.level, self.bitDepth, self.size) = (profile, level, bitDepth, size)
        (self.color, self.chromaFormat, hasColor) = (color, chromaFormat, true)
    }

    /// `color_config()` after the bit depth: color and chroma format, `nil` for RGB.
    private static func colorConfig(_ bits: inout BitReader, profile: Int, bitDepth: Int) -> (ColorInfo, ChromaFormat?)? {
        let monochrome = profile == 1 ? 0 : bits.read(1)
        guard let monochrome, let description = colorDescription(&bits) else { return nil }
        var color = description.0
        // sRGB is full range 4:4:4 without more bits.
        if monochrome == 0, description.isSRGB {
            color.range = .full
            return (color, nil)
        }
        guard let fullRange = bits.read(1) else { return nil }
        color.range = fullRange == 1 ? .full : .limited
        if monochrome == 1 { return (color, .monochrome) }
        guard let (horizontal, vertical) = subsampling(&bits, profile: profile, bitDepth: bitDepth) else { return nil }
        if horizontal == 1, vertical == 1 {
            guard let position = bits.read(2) else { return nil }
            color.chromaLocation = chromaLocation(position)
        }
        return (color, color.matrix == .identity ? nil : .subsampled(log2Horizontal: horizontal, log2Vertical: vertical))
    }

    /// From `frame_width_bits_minus_1` through `enable_restoration`: the largest frame size.
    private static func skipToColorConfig(_ bits: inout BitReader, reduced: Bool) -> PixelSize? {
        guard let widthBits = bits.read(4), let heightBits = bits.read(4),
              let width = bits.read(widthBits + 1), let height = bits.read(heightBits + 1) else { return nil }
        if !reduced {
            // frame_id_numbers_present_flag, then the two id lengths.
            guard let frameIDs = bits.read(1), frameIDs == 0 || bits.read(7) != nil else { return nil }
        }
        // use_128x128_superblock, enable_filter_intra, enable_intra_edge_filter.
        guard bits.read(3) != nil else { return nil }
        if !reduced, !skipTools(&bits) { return nil }
        // enable_superres, enable_cdef, enable_restoration.
        guard bits.read(3) != nil else { return nil }
        return PixelSize(width: width + 1, height: height + 1)
    }

    /// The described primaries, transfer, and matrix (unspecified unless described), and whether they are sRGB: BT.709
    /// primaries, sRGB transfer, identity matrix.
    private static func colorDescription(_ bits: inout BitReader) -> (ColorInfo, isSRGB: Bool)? {
        guard let described = bits.read(1) else { return nil }
        guard described == 1 else { return (ColorInfo(), false) }
        guard let primaries = bits.read(8), let transfer = bits.read(8), let matrix = bits.read(8) else { return nil }
        let color = ColorInfo(
            primaries: ColorPrimaries(h273: primaries), transfer: TransferCharacteristics(h273: transfer),
            matrix: MatrixCoefficients(h273: matrix)
        )
        return (color, primaries == 1 && transfer == 13 && matrix == 0)
    }

    /// log2 chroma subsampling: fixed by profile, signaled only for 12-bit Professional.
    private static func subsampling(_ bits: inout BitReader, profile: Int, bitDepth: Int) -> (Int, Int)? {
        switch profile {
        case 0: return (1, 1)
        case 1: return (0, 0)
        default:
            guard bitDepth == 12 else { return (1, 0) }
            guard let x = bits.read(1), let y = x == 1 ? bits.read(1) : 0 else { return nil }
            return (x, y)
        }
    }

    /// `chroma_sample_position`: 1 is co-sited horizontally with luma between two rows (H.273 type 0, left), 2 with
    /// the top-left luma sample (type 2); 0 is unknown.
    private static func chromaLocation(_ position: Int) -> ChromaLocation {
        switch position {
        case 1: .left
        case 2: .topLeft
        default: .unspecified
        }
    }

    /// Timing, decoder model, and operating points (§5.5.1); the first operating point's `seq_level_idx`.
    private static func skipOperatingPoints(_ bits: inout BitReader) -> Int? {
        guard let bufferDelayLength = skipTiming(&bits), let displayDelay = bits.read(1), let count = bits.read(5) else { return nil }
        var first: Int?
        for _ in 0...count {
            guard bits.read(12) != nil, let level = bits.read(5) else { return nil }
            first = first ?? level
            if level > 7, bits.read(1) == nil { return nil }
            // operating_parameters_info(): two buffer delays and low_delay_mode_flag.
            if bufferDelayLength > 0, !skipIfPresent(&bits, 2 * bufferDelayLength + 1) { return nil }
            if displayDelay == 1, !skipIfPresent(&bits, 4) { return nil }
        }
        return first
    }

    /// `timing_info()` and `decoder_model_info()`: the decoder model's buffer delay length, 0 without one.
    private static func skipTiming(_ bits: inout BitReader) -> Int? {
        guard let timing = bits.read(1) else { return nil }
        guard timing == 1 else { return 0 }
        // num_units_in_display_tick, time_scale, then equal_picture_interval and its uvlc.
        guard bits.read(32) != nil, bits.read(32) != nil, let equal = bits.read(1) else { return nil }
        if equal == 1, uvlc(&bits) == nil { return nil }
        guard let model = bits.read(1) else { return nil }
        guard model == 1 else { return 0 }
        // buffer_delay_length_minus_1, num_units_in_decoding_tick, buffer_removal_time_length_minus_1,
        // frame_presentation_time_length_minus_1.
        guard let length = bits.read(5), bits.read(32) != nil, bits.read(10) != nil else { return nil }
        return length + 1
    }

    /// A presence flag and, when set, `count` bits; `false` if truncated.
    private static func skipIfPresent(_ bits: inout BitReader, _ count: Int) -> Bool {
        guard let present = bits.read(1) else { return false }
        return present == 0 || bits.read(count) != nil
    }

    /// The coding tools from `enable_interintra_compound` through `order_hint_bits_minus_1`; `false` if truncated.
    private static func skipTools(_ bits: inout BitReader) -> Bool {
        // enable_interintra_compound, enable_masked_compound, enable_warped_motion, enable_dual_filter.
        guard bits.read(4) != nil, let orderHint = bits.read(1) else { return false }
        if orderHint == 1, bits.read(2) == nil { return false }
        guard let chooseScreenContent = bits.read(1) else { return false }
        var forceScreenContent = 2
        if chooseScreenContent == 0 {
            guard let force = bits.read(1) else { return false }
            forceScreenContent = force
        }
        if forceScreenContent > 0 {
            guard let chooseIntegerMV = bits.read(1) else { return false }
            if chooseIntegerMV == 0, bits.read(1) == nil { return false }
        }
        if orderHint == 1, bits.read(3) == nil { return false }
        return true
    }

    /// `uvlc()` (§4.10.3).
    private static func uvlc(_ bits: inout BitReader) -> Int? {
        var leadingZeros = 0
        while true {
            guard let bit = bits.read(1) else { return nil }
            if bit == 1 { break }
            leadingZeros += 1
            if leadingZeros >= 32 { return (1 << 32) - 1 }
        }
        guard let value = bits.read(leadingZeros) else { return nil }
        return (1 << leadingZeros) - 1 + value
    }
}
