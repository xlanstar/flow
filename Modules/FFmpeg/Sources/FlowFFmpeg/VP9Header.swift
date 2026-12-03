import FlowMedia

/// Stream facts from a VP9 keyframe's uncompressed header (VP9 Bitstream Specification §6.2). libavformat keeps no
/// complete record of them without a VP9 decoder or `avformat_find_stream_info` (docs/architecture/modules.md#ffmpeg).
struct VP9Header: Equatable {
    var profile: Int
    var bitDepth: Int
    /// `nil` for RGB.
    var chromaFormat: ChromaFormat?
    /// `.identity` for RGB.
    var matrix: MatrixCoefficients
    var range: ColorRange
    var size: PixelSize

    init(profile: Int, bitDepth: Int, chromaFormat: ChromaFormat?, matrix: MatrixCoefficients, range: ColorRange, size: PixelSize) {
        (self.profile, self.bitDepth, self.chromaFormat) = (profile, bitDepth, chromaFormat)
        (self.matrix, self.range, self.size) = (matrix, range, size)
    }

    /// Enough for the header up to the frame size.
    private static let headerBytes = 16

    /// The first frame of `packet`, which may be a superframe (Annex B); `nil` unless that frame is a keyframe.
    init?(packet: UnsafeRawBufferPointer) {
        let length = min(Self.firstFrameLength(packet), Self.headerBytes)
        var bits = BitReader(Array(packet.prefix(length)))
        // frame_marker, profile_low_bit, profile_high_bit.
        guard bits.read(2) == 2, let low = bits.read(1), let high = bits.read(1) else { return nil }
        profile = high << 1 | low
        if profile == 3, bits.read(1) != 0 { return nil }
        // show_existing_frame 0, frame_type 0 (KEY_FRAME), show_frame, error_resilient_mode, frame_sync_code.
        guard bits.read(1) == 0, bits.read(1) == 0, bits.read(2) != nil, bits.read(24) == 0x498342,
              let color = ColorConfig(&bits, profile: profile) else { return nil }
        (bitDepth, chromaFormat, matrix, range) = (color.bitDepth, color.chromaFormat, color.matrix, color.range)
        // frame_size (§6.2.3).
        guard let width = bits.read(16), let height = bits.read(16) else { return nil }
        size = PixelSize(width: width + 1, height: height + 1)
    }

    /// `color_config` (§6.2.2).
    private struct ColorConfig {
        var bitDepth = 8
        /// `nil` for RGB.
        var chromaFormat: ChromaFormat? = .yuv420
        var matrix = MatrixCoefficients.identity
        var range = ColorRange.full

        init?(_ bits: inout BitReader, profile: Int) {
            if profile >= 2 {
                guard let twelveBit = bits.read(1) else { return nil }
                bitDepth = twelveBit == 1 ? 12 : 10
            }
            guard let space = bits.read(3) else { return nil }
            let hasSubsampling = profile == 1 || profile == 3
            guard space != Self.rgb else {
                // RGB is 4:4:4 and only in profiles 1 and 3.
                guard hasSubsampling, bits.read(1) == 0 else { return nil }
                chromaFormat = nil
                return
            }
            guard let fullRange = bits.read(1) else { return nil }
            if hasSubsampling {
                guard let horizontal = bits.read(1), let vertical = bits.read(1), bits.read(1) == 0 else { return nil }
                chromaFormat = .subsampled(log2Horizontal: horizontal, log2Vertical: vertical)
            }
            matrix = Self.matrices[space]
            range = fullRange == 1 ? .full : .limited
        }

        /// `color_space` 7.
        private static let rgb = 7

        /// `color_space` 0–6 as FFmpeg maps them; 0 is unknown, 6 reserved.
        private static let matrices: [MatrixCoefficients] = [.unspecified, .bt470bg, .bt709, .smpte170m, .smpte240m, .bt2020NCL, .unspecified]
    }

    /// Of the first frame in a superframe, else of the packet.
    static func firstFrameLength(_ packet: UnsafeRawBufferPointer) -> Int {
        guard let marker = packet.last, marker & 0xE0 == 0xC0 else { return packet.count }
        let sizeBytes = Int(marker >> 3 & 0x03) + 1
        let frames = Int(marker & 0x07) + 1
        let indexSize = 2 + sizeBytes * frames
        guard packet.count >= indexSize, packet[packet.count - indexSize] == marker else { return packet.count }
        let start = packet.count - indexSize + 1
        let size = (0..<sizeBytes).reduce(0) { $0 | Int(packet[start + $1]) << (8 * $1) }
        return min(size, packet.count - indexSize)
    }

    // MARK: Configuration record

    /// VP9 level (Annex A) for `size` at `frameRate`, as libavformat estimates it; `nil` beyond level 6.2.
    static func level(size: PixelSize, frameRate: FrameRate?) -> Int? {
        let picture = Int64(size.width) * Int64(size.height)
        let rate = frameRate.map { picture * Int64($0.numerator) / Int64($0.denominator) } ?? 0
        guard picture > 0 else { return nil }
        return levels.first { rate <= $0.sampleRate && picture <= $0.pictureSize }?.level
    }

    private struct Level {
        let level: Int
        let sampleRate: Int64
        let pictureSize: Int64

        init(_ level: Int, _ sampleRate: Int64, _ pictureSize: Int64) {
            (self.level, self.sampleRate, self.pictureSize) = (level, sampleRate, pictureSize)
        }
    }

    private static let levels = [
        Level(10, 829_440, 36_864), Level(11, 2_764_800, 73_728), Level(20, 4_608_000, 122_880), Level(21, 9_216_000, 245_760),
        Level(30, 20_736_000, 552_960), Level(31, 36_864_000, 983_040), Level(40, 83_558_400, 2_228_224),
        Level(41, 160_432_128, 2_228_224), Level(50, 311_951_360, 8_912_896), Level(51, 588_251_136, 8_912_896),
        Level(52, 1_176_502_272, 8_912_896), Level(60, 1_176_502_272, 35_651_584), Level(61, 2_353_004_544, 35_651_584),
        Level(62, 4_706_009_088, 35_651_584),
    ]

    /// The `vpcC` box payload (VP Codec ISO Media File Format Binding §2.3) for `format`: version 1 and flags, then the
    /// record without codec initialization data, which VP9 has none of. `nil` for 4:4:0, which it cannot express.
    static func configurationRecord(_ format: VideoFormat) -> [UInt8]? {
        let subsampling: UInt8
        switch format.chromaFormat {
        // 0: 4:2:0 sited left of luma; 1: co-sited with it.
        case .yuv420: subsampling = format.color.chromaLocation == .left ? 0 : 1
        case .yuv422: subsampling = 2
        // RGB is 4:4:4.
        case .yuv444, nil: subsampling = 3
        default: return nil
        }
        let color = format.color
        return [
            1, 0, 0, 0,
            UInt8(clamping: format.profile ?? 0), UInt8(clamping: format.level ?? 0),
            UInt8(clamping: format.bitDepth) << 4 | subsampling << 1 | (color.range == .full ? 1 : 0),
            UInt8(clamping: color.primaries.h273), UInt8(clamping: color.transfer.h273), UInt8(clamping: color.matrix.h273),
            0, 0,
        ]
    }
}
