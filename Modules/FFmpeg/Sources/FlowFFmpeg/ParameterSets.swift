import CoreMedia
import CoreVideo
import FlowMedia
import Foundation

/// Stream facts from an avcC / hvcC record that libavformat leaves empty without a video decoder or
/// `avformat_find_stream_info` (skipped: it reads ahead and delays the first frame).
struct ParameterSets {
    var profile: Int?
    var level: Int?
    var bitDepth = 8
    /// `nil` when the SPS cannot be parsed.
    var chromaFormat: ChromaFormat?
    var chromaBitDepth: Int?
    /// From the SPS VUI; fields stay unspecified where the stream does not signal them.
    var color = ColorInfo()
    var hasRange = false
    var pixelAspectRatio: PixelAspectRatio?
    /// From HEVC prefix SEI in the record (x265 writes HDR10 metadata there).
    var hdr: HDRMetadata?
    /// Picture size after cropping; for containers without one (MPEG-TS).
    var size: PixelSize?
    /// `VideoFormat.reorderDepth`: the largest over the record's SPS.
    var reorderDepth: Int?
    /// `.progressive` when pictures are coded only as frames: H.264 `frame_mbs_only_flag` in every SPS, HEVC
    /// `general_progressive_source_flag` without `general_interlaced_source_flag`; `nil` otherwise.
    var fieldOrder: FieldOrder?
    /// H.264 VUI timing of the first SPS: `time_scale` ÷ (2 × `num_units_in_tick`), the rate of two-field frames.
    var frameRate: FrameRate?
    /// The first SPS signals each picture's fields (`pic_struct_present_flag`), so frames may repeat one (soft telecine).
    var signalsPictureStructure = false

    init?(codec: CodecID, extradata: [UInt8]) {
        let record: Record? = switch codec {
        case .h264: Self.avcC(extradata)
        case .hevc: Self.hvcC(extradata)
        default: nil
        }
        guard let record else { return nil }
        self = record.facts
        readVUI(codec: codec, record: record)
    }

    // MARK: Records

    private struct Record {
        var facts: ParameterSets
        var nalLengthSize: Int
        /// Parameter sets, then HEVC SEI, in record order.
        var nalUnits: [ArraySlice<UInt8>]
    }

    private init(profile: Int?, level: Int?) {
        self.profile = profile
        self.level = level
    }

    /// ISO/IEC 14496-15 §5.3.3.1 `AVCDecoderConfigurationRecord`.
    private static func avcC(_ bytes: [UInt8]) -> Record? {
        guard bytes.count >= 7, bytes[0] == 1 else { return nil }
        var facts = ParameterSets(profile: Int(bytes[1]), level: Int(bytes[3]))
        var reader = ByteReader(bytes: bytes, offset: 5)
        var units: [ArraySlice<UInt8>] = []
        var spsSets: [H264SPS] = []
        guard let spsCount = reader.byte().map({ Int($0 & 0x1F) }) else { return nil }
        for _ in 0..<spsCount {
            guard let unit = reader.unit() else { return nil }
            units.append(unit)
            spsSets.append(H264SPS(unit))
        }
        guard let ppsCount = reader.byte() else { return nil }
        for _ in 0..<ppsCount {
            guard let unit = reader.unit() else { return nil }
            units.append(unit)
        }
        if let sps = spsSets.first {
            facts.bitDepth = sps.bitDepth
            facts.chromaFormat = sps.chromaFormat
            facts.chromaBitDepth = sps.chromaBitDepth
            facts.frameRate = sps.frameRate
            facts.signalsPictureStructure = sps.signalsPictureStructure
            facts.color.chromaLocation = sps.chromaLocation
        }
        facts.reorderDepth = spsSets.compactMap(\.reorderDepth).max()
        if !spsSets.isEmpty, spsSets.allSatisfy({ $0.framesOnly == true }) { facts.fieldOrder = .progressive }
        return Record(facts: facts, nalLengthSize: Int(bytes[4] & 0x03) + 1, nalUnits: units)
    }

    /// ISO/IEC 14496-15 §8.3.3.1 `HEVCDecoderConfigurationRecord`.
    private static func hvcC(_ bytes: [UInt8]) -> Record? {
        guard bytes.count >= 23, bytes[0] == 1 else { return nil }
        var facts = ParameterSets(profile: Int(bytes[1] & 0x1F), level: Int(bytes[12]))
        facts.bitDepth = Int(bytes[17] & 0x07) + 8
        facts.chromaFormat = ChromaFormat(chromaFormatIDC: Int(bytes[16] & 0x03))
        facts.chromaBitDepth = facts.chromaFormat == .monochrome ? nil : Int(bytes[18] & 0x07) + 8
        // The first two of general_constraint_indicator_flags.
        if bytes[6] >> 6 == 0b10 { facts.fieldOrder = .progressive }
        var reader = ByteReader(bytes: bytes, offset: 23)
        var units: [ArraySlice<UInt8>] = []
        var reorderDepths: [Int] = []
        for _ in 0..<bytes[22] {
            guard let type = reader.byte(), let count = reader.uint16() else { return nil }
            for _ in 0..<count {
                guard let unit = reader.unit() else { return nil }
                // VPS, SPS, PPS, and prefix / suffix SEI, which CoreMedia also reads.
                if [32, 33, 34, 39, 40].contains(type & 0x3F) { units.append(unit) }
                // The base layer's SPS (`nuh_layer_id` 0).
                if type & 0x3F == 33, unit.count > 2, unit[unit.startIndex] & 1 == 0, unit[unit.startIndex + 1] >> 3 == 0,
                   let depth = HEVCSPS(unit).reorderDepth {
                    reorderDepths.append(depth)
                }
            }
        }
        facts.reorderDepth = reorderDepths.max()
        return Record(facts: facts, nalLengthSize: Int(bytes[21] & 0x03) + 1, nalUnits: units)
    }

    // MARK: VUI

    /// Lets CoreMedia parse the SPS VUI (color description, chroma siting, aspect ratio) and HEVC HDR10 SEI.
    private mutating func readVUI(codec: CodecID, record: Record) {
        // A malformed SEI must not cost the VUI: retry with the parameter sets alone.
        let isHEVCSEI = { (unit: ArraySlice<UInt8>) in codec == .hevc && [39, 40].contains((unit.first ?? 0) >> 1 & 0x3F) }
        guard let description = Self.formatDescription(codec: codec, units: record.nalUnits, nalLengthSize: record.nalLengthSize)
            ?? Self.formatDescription(codec: codec, units: record.nalUnits.filter { !isHEVCSEI($0) }, nalLengthSize: record.nalLengthSize)
        else { return }

        func string(_ key: CFString) -> CFString? {
            (CMFormatDescriptionGetExtension(description, extensionKey: key) as? String).map { $0 as CFString }
        }
        if let value = string(kCMFormatDescriptionExtension_ColorPrimaries) {
            color.primaries = ColorPrimaries(h273: Int(CVColorPrimariesGetIntegerCodePointForString(value)))
        }
        if let value = string(kCMFormatDescriptionExtension_TransferFunction) {
            color.transfer = TransferCharacteristics(h273: Int(CVTransferFunctionGetIntegerCodePointForString(value)))
        }
        if let value = string(kCMFormatDescriptionExtension_YCbCrMatrix) {
            color.matrix = MatrixCoefficients(h273: Int(CVYCbCrMatrixGetIntegerCodePointForString(value)))
        }
        // CoreMedia reads H.264's top left (2) as center (macOS 27.3), so the H.264 SPS's own comes first.
        if color.chromaLocation == .unspecified, let value = string(kCMFormatDescriptionExtension_ChromaLocationTopField) {
            color.chromaLocation = Self.chromaLocations[value as String] ?? .unspecified
        }
        if let full = CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_FullRangeVideo) as? Bool {
            color.range = full ? .full : .limited
            hasRange = true
        }
        if let ratio = CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_PixelAspectRatio)
            as? [String: Int],
           let horizontal = ratio[kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing as String],
           let vertical = ratio[kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing as String],
           horizontal > 0, vertical > 0, horizontal != vertical {
            pixelAspectRatio = PixelAspectRatio(Int32(clamping: horizontal), Int32(clamping: vertical))
        }
        hdr = Self.hdr(description)
        let dimensions = CMVideoFormatDescriptionGetDimensions(description)
        if dimensions.width > 0, dimensions.height > 0 { size = PixelSize(width: Int(dimensions.width), height: Int(dimensions.height)) }
    }

    // MARK: Synthesis

    /// The avcC / hvcC record of parameter set NAL units found in the stream (MPEG-TS, AVI), as CoreMedia writes it for
    /// MP4: SPS and PPS, and for HEVC VPS and prefix SEI (HDR10 metadata); `nil` without a complete set.
    static func record(codec: CodecID, units: [ArraySlice<UInt8>]) -> [UInt8]? {
        var kept: [ArraySlice<UInt8>] = []
        for unit in units where !kept.contains(where: { $0.elementsEqual(unit) }) {
            guard let header = unit.first else { continue }
            if codec == .h264 ? [7, 8].contains(header & 0x1F) : [32, 33, 34, 39].contains(header >> 1 & 0x3F) { kept.append(unit) }
        }
        guard let description = formatDescription(codec: codec, units: kept, nalLengthSize: 4),
              let atoms = CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
              as? [String: Any],
              let record = atoms[codec == .h264 ? "avcC" : "hvcC"] as? Data else { return nil }
        return [UInt8](record)
    }

    private static func formatDescription(codec: CodecID, units: [ArraySlice<UInt8>], nalLengthSize: Int) -> CMFormatDescription? {
        guard !units.isEmpty else { return nil }
        let joined = units.flatMap(\.self)
        var description: CMFormatDescription?
        joined.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            var pointers: [UnsafePointer<UInt8>] = []
            var offset = 0
            for unit in units {
                pointers.append(base + offset)
                offset += unit.count
            }
            let sizes = units.map(\.count)
            let length = Int32(nalLengthSize)
            _ = codec == .h264
                ? CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil, parameterSetCount: pointers.count, parameterSetPointers: pointers,
                    parameterSetSizes: sizes, nalUnitHeaderLength: length, formatDescriptionOut: &description
                )
                : CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: nil, parameterSetCount: pointers.count, parameterSetPointers: pointers,
                    parameterSetSizes: sizes, nalUnitHeaderLength: length, extensions: nil, formatDescriptionOut: &description
                )
        }
        return description
    }

    /// Mastering display (D.2.28) and content light level (D.2.35) SEI payloads, as CoreMedia exposes them.
    private static func hdr(_ description: CMFormatDescription) -> HDRMetadata? {
        func data(_ key: CFString) -> [UInt8]? {
            (CMFormatDescriptionGetExtension(description, extensionKey: key) as? Data).map { [UInt8]($0) }
        }
        var metadata = HDRMetadata()
        if let bytes = data(kCMFormatDescriptionExtension_MasteringDisplayColorVolume), bytes.count == 24 {
            var reader = ByteReader(bytes: bytes, offset: 0)
            var points: [SIMD2<Double>] = []
            // G, B, R, white point in units of 0.00002.
            for _ in 0..<4 {
                guard let x = reader.uint16(), let y = reader.uint16() else { break }
                points.append(SIMD2(Double(x) / 50_000, Double(y) / 50_000))
            }
            if points.count == 4, let max = reader.uint32(), let min = reader.uint32() {
                metadata.displayPrimaries = [points[2], points[0], points[1], points[3]]
                // Units of 0.0001 cd/m².
                metadata.displayLuminance = Double(min) / 10_000...Double(Swift.max(min, max)) / 10_000
            }
        }
        if let bytes = data(kCMFormatDescriptionExtension_ContentLightLevelInfo), bytes.count == 4 {
            var reader = ByteReader(bytes: bytes, offset: 0)
            metadata.maxCLL = reader.uint16().map(Int.init) ?? 0
            metadata.maxFALL = reader.uint16().map(Int.init) ?? 0
        }
        return metadata.isEmpty ? nil : metadata
    }

    private static let chromaLocations: [String: ChromaLocation] = [
        kCVImageBufferChromaLocation_Left as String: .left,
        kCVImageBufferChromaLocation_Center as String: .center,
        kCVImageBufferChromaLocation_TopLeft as String: .topLeft,
        kCVImageBufferChromaLocation_Top as String: .top,
        kCVImageBufferChromaLocation_BottomLeft as String: .bottomLeft,
        kCVImageBufferChromaLocation_Bottom as String: .bottom,
    ]
}

/// Big-endian reader over a configuration record.
private struct ByteReader {
    let bytes: [UInt8]
    var offset: Int

    mutating func byte() -> UInt8? {
        guard offset < bytes.count else { return nil }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func uint16() -> UInt16? {
        guard let high = byte(), let low = byte() else { return nil }
        return UInt16(high) << 8 | UInt16(low)
    }

    mutating func uint32() -> UInt32? {
        guard let high = uint16(), let low = uint16() else { return nil }
        return UInt32(high) << 16 | UInt32(low)
    }

    /// A 16-bit length followed by that many bytes.
    mutating func unit() -> ArraySlice<UInt8>? {
        guard let length = uint16().map(Int.init), offset + length <= bytes.count, length > 0 else { return nil }
        defer { offset += length }
        return bytes[offset..<(offset + length)]
    }
}

/// Chroma format, bit depths, frame coding, timing, chroma siting, and reorder depth from an H.264 SPS (ITU-T H.264
/// §7.3.2.1.1, E.1.1); the avcC header lacks them.
private struct H264SPS {
    /// `nil` when unreadable. Profiles without these fields are 4:2:0 8-bit (§7.4.2.1.1).
    var chromaFormat: ChromaFormat?
    var bitDepth = 8
    var chromaBitDepth: Int?
    /// `nil` when unreadable.
    var reorderDepth: Int?
    /// `frame_mbs_only_flag`; `nil` when unreadable.
    var framesOnly: Bool?
    /// From the VUI; see `ParameterSets`.
    var frameRate: FrameRate?
    var signalsPictureStructure = false
    var chromaLocation = ChromaLocation.unspecified

    private static let highProfiles: Set<Int> = [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135]
    /// Intra-only with `constraint_set3_flag` (E.2.1).
    private static let intraProfiles: Set<Int> = [44, 86, 100, 110, 122, 244]
    /// MaxDpbFrames' upper bound (A.3.1).
    private static let maxDpbFrames = 16

    init(_ nal: ArraySlice<UInt8>) {
        var bits = BitReader(rbsp: nal.dropFirst())
        guard bits.bytes.count >= 4, let profile = bits.read(8), let constraints = bits.read(8), let level = bits.read(8) else { return }
        let hasChromaFormat = Self.highProfiles.contains(profile)
        if !hasChromaFormat { (chromaFormat, chromaBitDepth) = (.yuv420, 8) }
        // seq_parameter_set_id
        guard bits.unsignedExpGolomb() != nil else { return }
        if hasChromaFormat {
            guard let idc = bits.unsignedExpGolomb() else { return }
            readBitDepthsAndScaling(&bits, chromaFormatIDC: idc)
        }
        readFrameCoding(&bits, profile: profile, constraints: constraints, level: level)
    }

    /// `separate_colour_plane_flag` through the scaling matrices of High profiles.
    private mutating func readBitDepthsAndScaling(_ bits: inout BitReader, chromaFormatIDC idc: Int) {
        if idc == 3 { bits.skip(1) }
        let lumaDepth = bits.unsignedExpGolomb()
        let chromaDepth = bits.unsignedExpGolomb()
        if let format = ChromaFormat(chromaFormatIDC: idc), let lumaDepth, let chromaDepth {
            (chromaFormat, bitDepth, chromaBitDepth) = (format, lumaDepth + 8, format == .monochrome ? nil : chromaDepth + 8)
        }
        // qpprime_y_zero_transform_bypass_flag
        bits.skip(1)
        if bits.read(1) == 1 {
            for list in 0..<(idc == 3 ? 12 : 8) where bits.read(1) == 1 {
                bits.skipScalingList(list < 6 ? 16 : 64)
            }
        }
    }

    /// `log2_max_frame_num_minus4` onward. The reorder depth is `max_num_reorder_frames` from the VUI, else inferred
    /// (E.2.1): none for intra profiles, none with POC type 2 (display order is decode order), else MaxDpbFrames from
    /// the level (Table A-1).
    private mutating func readFrameCoding(_ bits: inout BitReader, profile: Int, constraints: Int, level: Int) {
        guard bits.unsignedExpGolomb() != nil, let pocType = bits.unsignedExpGolomb(), bits.skipPOC(type: pocType),
              bits.unsignedExpGolomb() != nil else { return }
        // gaps_in_frame_num_value_allowed_flag
        bits.skip(1)
        guard let (frameMacroblocks, framesOnly) = bits.frameMacroblocks() else { return }
        self.framesOnly = framesOnly
        let vui = bits.read(1) == 1 ? bits.vui() : H264VUI()
        if let timing = vui.timing, timing.unitsInTick > 0, timing.timeScale > 0,
           let scale = Int32(exactly: timing.timeScale), let units = Int32(exactly: 2 * timing.unitsInTick) {
            frameRate = FrameRate(scale, units)
        }
        signalsPictureStructure = vui.hasPictureStructure
        chromaLocation = vui.chromaLocation
        reorderDepth = if let depth = vui.reorderFrames {
            depth
        } else if constraints & 0x10 != 0, Self.intraProfiles.contains(profile) {
            0
        } else if pocType == 2 {
            0
        } else if let dpb = Self.maxDpbMbs(level: level) {
            min(dpb / max(frameMacroblocks, 1), Self.maxDpbFrames)
        } else {
            Self.maxDpbFrames
        }
    }

    /// Table A-1 MaxDpbMbs by `level_idc`; level 1b (9, or 11 with constraint_set3) takes level 1.1's larger value.
    private static func maxDpbMbs(level: Int) -> Int? {
        switch level {
        case 9, 10: 396
        case 11: 900
        case 12, 13, 20: 2376
        case 21: 4752
        case 22, 30: 8100
        case 31: 18_000
        case 32: 20_480
        case 40, 41: 32_768
        case 42: 34_816
        case 50: 110_400
        case 51, 52: 184_320
        case 60, 61, 62: 696_320
        default: nil
        }
    }
}

/// Reorder depth from an HEVC SPS (ITU-T H.265 §7.3.2.2.1).
private struct HEVCSPS {
    /// `sps_max_num_reorder_pics` of the highest sub-layer; `nil` when unreadable.
    var reorderDepth: Int?

    init(_ nal: ArraySlice<UInt8>) {
        var bits = BitReader(rbsp: nal.dropFirst(2))
        // sps_video_parameter_set_id
        bits.skip(4)
        guard let subLayers = bits.read(3) else { return }
        // sps_temporal_id_nesting_flag
        bits.skip(1)
        bits.skipProfileTierLevel(subLayers: subLayers)
        guard bits.unsignedExpGolomb() != nil, let chromaFormat = bits.unsignedExpGolomb() else { return }
        if chromaFormat == 3 { bits.skip(1) }
        // Picture size, conformance window, bit depths, and log2_max_pic_order_cnt_lsb_minus4.
        bits.skipExpGolomb(2)
        if bits.read(1) == 1 { bits.skipExpGolomb(4) }
        bits.skipExpGolomb(3)
        guard let ordering = bits.read(1) else { return }
        for _ in (ordering == 1 ? 0 : subLayers)...subLayers {
            _ = bits.unsignedExpGolomb()
            reorderDepth = bits.unsignedExpGolomb()
            _ = bits.unsignedExpGolomb()
        }
    }
}

/// The H.264 VUI fields Flow reads (E.1.1).
private struct H264VUI {
    struct Timing {
        var unitsInTick: Int
        var timeScale: Int
    }

    var timing: Timing?
    /// `pic_struct_present_flag`.
    var hasPictureStructure = false
    /// `chroma_sample_loc_type_top_field`.
    var chromaLocation = ChromaLocation.unspecified
    /// `max_num_reorder_frames`; `nil` without `bitstream_restriction_flag`.
    var reorderFrames: Int?
}

/// H.264 SPS and VUI fields (§7.3.2.1.1, E.1.1).
private extension BitReader {
    /// §7.3.2.1.1.1.
    mutating func skipScalingList(_ size: Int) {
        var last = 8
        var next = 8
        for _ in 0..<size {
            if next != 0 {
                guard let delta = signedExpGolomb() else { return }
                next = (last + delta + 256) % 256
            }
            last = next == 0 ? last : next
        }
    }

    /// `pic_order_cnt_type`'s fields; `false` if truncated.
    mutating func skipPOC(type: Int) -> Bool {
        switch type {
        case 0:
            return unsignedExpGolomb() != nil
        case 1:
            skip(1)
            skipExpGolomb(2)
            guard let cycle = unsignedExpGolomb() else { return false }
            skipExpGolomb(cycle)
            return true
        default:
            return true
        }
    }

    /// Macroblocks per frame and `frame_mbs_only_flag`, through `frame_cropping`.
    mutating func frameMacroblocks() -> (Int, framesOnly: Bool)? {
        guard let width = unsignedExpGolomb(), let height = unsignedExpGolomb(), let frameMbsOnly = read(1) else { return nil }
        if frameMbsOnly == 0 { skip(1) }
        skip(1)
        if read(1) == 1 { skipExpGolomb(4) }
        return ((width + 1) * (height + 1) * (2 - frameMbsOnly), frameMbsOnly == 1)
    }

    /// `vui_parameters()` after `vui_parameters_present_flag`.
    mutating func vui() -> H264VUI {
        var vui = H264VUI()
        if read(1) == 1, read(8) == 255 { skip(32) }
        if read(1) == 1 { skip(1) }
        if read(1) == 1 {
            skip(4)
            if read(1) == 1 { skip(24) }
        }
        if read(1) == 1 {
            vui.chromaLocation = ChromaLocation(h273: unsignedExpGolomb())
            // chroma_sample_loc_type_bottom_field
            skipExpGolomb(1)
        }
        if read(1) == 1, let units = read(32), let scale = read(32) {
            vui.timing = H264VUI.Timing(unitsInTick: units, timeScale: scale)
            // fixed_frame_rate_flag
            skip(1)
        }
        let nalHRD = read(1) == 1
        if nalHRD { skipHRD() }
        let vclHRD = read(1) == 1
        if vclHRD { skipHRD() }
        if nalHRD || vclHRD { skip(1) }
        vui.hasPictureStructure = read(1) == 1
        guard read(1) == 1 else { return vui }
        skip(1)
        skipExpGolomb(4)
        vui.reorderFrames = unsignedExpGolomb()
        return vui
    }

    /// E.1.2.
    mutating func skipHRD() {
        guard let count = unsignedExpGolomb() else { return }
        skip(8)
        for _ in 0...count {
            skipExpGolomb(2)
            skip(1)
        }
        skip(20)
    }

    /// H.265 §7.3.3 with `profilePresentFlag` 1.
    mutating func skipProfileTierLevel(subLayers: Int) {
        skip(96)
        let present = (0..<subLayers).map { _ in (profile: read(1) == 1, level: read(1) == 1) }
        if subLayers > 0 { skip(2 * (8 - subLayers)) }
        for layer in present {
            if layer.profile { skip(88) }
            if layer.level { skip(8) }
        }
    }
}
