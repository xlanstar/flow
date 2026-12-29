public import CoreVideo
public import FlowMedia

/// Chroma subsampling of a frame layout (the decoder output's memory arrangement); the source's is `ChromaFormat`.
public enum ChromaSubsampling: String, Sendable, Hashable, CaseIterable {
    case yuv420
    case yuv422
    case yuv444

    /// Luma samples per chroma sample horizontally (2, 2, 1).
    public var horizontalFactor: Int {
        switch self {
        case .yuv420, .yuv422: 2
        case .yuv444: 1
        }
    }

    /// Luma samples per chroma sample vertically (2, 1, 1).
    public var verticalFactor: Int {
        switch self {
        case .yuv420: 2
        case .yuv422, .yuv444: 1
        }
    }

    /// Chroma plane size for a luma plane of `size` (rounded up).
    public func chromaSize(for size: PixelSize) -> PixelSize {
        let (fx, fy) = (horizontalFactor, verticalFactor)
        return PixelSize(width: (size.width + fx - 1) / fx, height: (size.height + fy - 1) / fy)
    }
}

/// Memory arrangement of decoded frames without alpha in IOSurface-backed `CVPixelBuffer`s, described by its properties
/// (docs/architecture/rendering.md#built-in-steps); consumers read the properties, never branch on `name`.
///
/// Range is carried by `ColorInfo.range`, not by the format.
public struct VideoPixelFormat: Sendable, Hashable, CustomStringConvertible {
    /// How samples are split into planes.
    public enum PlaneLayout: String, Sendable, Hashable {
        /// Y' plane, then one plane of interleaved CbCr.
        case biPlanar
        /// Y' plane only (monochrome); chroma is neutral.
        case luma
        /// Y', Cb, and Cr planes; G, B, and R for `ColorModel.rgb`.
        case triPlanar

        public var planeCount: Int {
            switch self {
            case .biPlanar: 2
            case .luma: 1
            case .triPlanar: 3
            }
        }

        /// Samples per pixel of plane `index`.
        public func components(ofPlane index: Int) -> Int {
            switch self {
            case .biPlanar: index == 0 ? 1 : 2
            case .luma, .triPlanar: 1
            }
        }

        /// Whether plane `index` holds chroma (B or R for `ColorModel.rgb`), at the subsampled size.
        public func isChroma(plane index: Int) -> Bool {
            switch self {
            case .biPlanar, .triPlanar: index > 0
            case .luma: false
            }
        }
    }

    /// What the planes hold.
    public enum ColorModel: String, Sendable, Hashable {
        /// Y', then Cb and Cr.
        case yCbCr
        /// G, B, R, in the planes Y', Cb, Cr would take (H.273's identity matrix), none subsampled.
        case rgb
    }

    /// Where the `bitDepth` bits sit in a sample wider than them.
    public enum SampleAlignment: String, Sendable, Hashable {
        /// In the high bits (e.g. 10-bit in 16-bit samples, `p010`).
        case high
        /// In the low bits (e.g. FFmpeg's `yuv420p10le`).
        case low
    }

    /// One row of `properties`.
    private struct Properties {
        var name: String
        var planeLayout = PlaneLayout.biPlanar
        var chromaSubsampling: ChromaSubsampling?
        var bitDepth: Int
        var alignment = SampleAlignment.high
        var colorModel = ColorModel.yCbCr
        var cvLimited: OSType
        var cvFull: OSType
        /// CoreVideo has no type for it: `cvLimited` (both ranges) is Flow's, described to CoreVideo by `registered`.
        var isCustom = false
    }

    // In `allCases` order.
    private static let properties: [Properties] = [
        Properties(
            name: "nv12", chromaSubsampling: .yuv420, bitDepth: 8,
            cvLimited: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, cvFull: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        ),
        Properties(
            name: "p010", chromaSubsampling: .yuv420, bitDepth: 10,
            cvLimited: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, cvFull: kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        ),
        Properties(
            name: "nv16", chromaSubsampling: .yuv422, bitDepth: 8,
            cvLimited: kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange, cvFull: kCVPixelFormatType_422YpCbCr8BiPlanarFullRange
        ),
        Properties(
            name: "p210", chromaSubsampling: .yuv422, bitDepth: 10,
            cvLimited: kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, cvFull: kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
        ),
        Properties(
            name: "nv24", chromaSubsampling: .yuv444, bitDepth: 8,
            cvLimited: kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange, cvFull: kCVPixelFormatType_444YpCbCr8BiPlanarFullRange
        ),
        Properties(
            name: "p410", chromaSubsampling: .yuv444, bitDepth: 10,
            cvLimited: kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange, cvFull: kCVPixelFormatType_444YpCbCr10BiPlanarFullRange
        ),
        // CoreVideo has one type for both ranges.
        Properties(
            name: "gray", planeLayout: .luma, chromaSubsampling: nil, bitDepth: 8,
            cvLimited: kCVPixelFormatType_OneComponent8, cvFull: kCVPixelFormatType_OneComponent8
        ),
        Properties(
            name: "gray10", planeLayout: .luma, chromaSubsampling: nil, bitDepth: 10,
            cvLimited: kCVPixelFormatType_OneComponent10, cvFull: kCVPixelFormatType_OneComponent10
        ),
        Properties(
            name: "yuv420p", planeLayout: .triPlanar, chromaSubsampling: .yuv420, bitDepth: 8,
            cvLimited: kCVPixelFormatType_420YpCbCr8Planar, cvFull: kCVPixelFormatType_420YpCbCr8PlanarFullRange
        ),
        Properties(
            name: "yuv422p", planeLayout: .triPlanar, chromaSubsampling: .yuv422, bitDepth: 8,
            cvLimited: fourCC("Fy22"), cvFull: fourCC("Fy22"), isCustom: true
        ),
        Properties(
            name: "yuv444p", planeLayout: .triPlanar, chromaSubsampling: .yuv444, bitDepth: 8,
            cvLimited: fourCC("Fy44"), cvFull: fourCC("Fy44"), isCustom: true
        ),
        Properties(
            name: "yuv420p10", planeLayout: .triPlanar, chromaSubsampling: .yuv420, bitDepth: 10, alignment: .low,
            cvLimited: fourCC("Fx20"), cvFull: fourCC("Fx20"), isCustom: true
        ),
        Properties(
            name: "yuv422p10", planeLayout: .triPlanar, chromaSubsampling: .yuv422, bitDepth: 10, alignment: .low,
            cvLimited: fourCC("Fx22"), cvFull: fourCC("Fx22"), isCustom: true
        ),
        Properties(
            name: "yuv444p10", planeLayout: .triPlanar, chromaSubsampling: .yuv444, bitDepth: 10, alignment: .low,
            cvLimited: fourCC("Fx44"), cvFull: fourCC("Fx44"), isCustom: true
        ),
        Properties(
            name: "gbrp", planeLayout: .triPlanar, chromaSubsampling: nil, bitDepth: 8, colorModel: .rgb,
            cvLimited: fourCC("Fg44"), cvFull: fourCC("Fg44"), isCustom: true
        ),
        Properties(
            name: "gbrp10", planeLayout: .triPlanar, chromaSubsampling: nil, bitDepth: 10, alignment: .low, colorModel: .rgb,
            cvLimited: fourCC("Fh44"), cvFull: fourCC("Fh44"), isCustom: true
        ),
        Properties(
            name: "yuv420p12", planeLayout: .triPlanar, chromaSubsampling: .yuv420, bitDepth: 12, alignment: .low,
            cvLimited: fourCC("Fw20"), cvFull: fourCC("Fw20"), isCustom: true
        ),
        Properties(
            name: "yuv422p12", planeLayout: .triPlanar, chromaSubsampling: .yuv422, bitDepth: 12, alignment: .low,
            cvLimited: fourCC("Fw22"), cvFull: fourCC("Fw22"), isCustom: true
        ),
        Properties(
            name: "yuv444p12", planeLayout: .triPlanar, chromaSubsampling: .yuv444, bitDepth: 12, alignment: .low,
            cvLimited: fourCC("Fw44"), cvFull: fourCC("Fw44"), isCustom: true
        ),
        Properties(
            name: "gbrp12", planeLayout: .triPlanar, chromaSubsampling: nil, bitDepth: 12, alignment: .low, colorModel: .rgb,
            cvLimited: fourCC("Fi44"), cvFull: fourCC("Fi44"), isCustom: true
        ),
        Properties(
            name: "gray10le", planeLayout: .luma, chromaSubsampling: nil, bitDepth: 10, alignment: .low,
            cvLimited: fourCC("Fx00"), cvFull: fourCC("Fx00"), isCustom: true
        ),
        Properties(
            name: "gray12le", planeLayout: .luma, chromaSubsampling: nil, bitDepth: 12, alignment: .low,
            cvLimited: fourCC("Fw00"), cvFull: fourCC("Fw00"), isCustom: true
        ),
        // CoreVideo names them video range; the codes fill 16 bits, so range comes from `ColorInfo` as for the others.
        Properties(
            name: "p216", chromaSubsampling: .yuv422, bitDepth: 16,
            cvLimited: kCVPixelFormatType_422YpCbCr16BiPlanarVideoRange, cvFull: kCVPixelFormatType_422YpCbCr16BiPlanarVideoRange
        ),
        Properties(
            name: "p416", chromaSubsampling: .yuv444, bitDepth: 16,
            cvLimited: kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange, cvFull: kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange
        ),
    ]

    private static func fourCC(_ code: StaticString) -> OSType {
        code.withUTF8Buffer { $0.reduce(0) { $0 << 8 | OSType($1) } }
    }

    /// Describes the custom types to CoreVideo, once per process, before any buffer of them exists: pools then lay out
    /// their IOSurface planes, and `CVPixelBufferGetPlaneCount` and friends read them.
    private static let registered: Void = {
        for row in properties where row.isCustom {
            let subsampling = row.chromaSubsampling ?? .yuv444
            let planes = (0..<row.planeLayout.planeCount).map { plane in
                let chroma = row.planeLayout.isChroma(plane: plane)
                return [
                    kCVPixelFormatBitsPerBlock: row.planeLayout.components(ofPlane: plane) * (row.bitDepth + 7) / 8 * 8,
                    kCVPixelFormatBlockWidth: 1,
                    kCVPixelFormatBlockHeight: 1,
                    kCVPixelFormatHorizontalSubsampling: chroma ? subsampling.horizontalFactor : 1,
                    kCVPixelFormatVerticalSubsampling: chroma ? subsampling.verticalFactor : 1,
                ] as [CFString: Int]
            }
            var description: [CFString: Any] = [
                kCVPixelFormatName: "Flow \(row.name)",
                kCVPixelFormatConstant: row.cvLimited,
                kCVPixelFormatContainsYCbCr: row.colorModel == .yCbCr,
                kCVPixelFormatContainsRGB: row.colorModel == .rgb,
                kCVPixelFormatContainsAlpha: false,
                kCVPixelFormatBitsPerComponent: row.bitDepth,
            ]
            // Luma alone is one non-planar image, as CoreVideo's `L008` and `L010` are.
            if row.planeLayout == .luma {
                description.merge(planes[0].mapValues { $0 as Any }) { $1 }
            } else {
                description[kCVPixelFormatPlanes] = planes
            }
            CVPixelFormatDescriptionRegisterDescriptionWithPixelFormatType(description as CFDictionary, row.cvLimited)
        }
    }()

    // An index, not the properties themselves: the data plane copies and compares the format with every frame's
    // textures, so it stays one byte; the properties are read on the control plane and on texture cache misses.
    private let index: UInt8

    private init(index: UInt8) {
        self.index = index
    }

    private var row: Properties { Self.properties[Int(index)] }

    /// 8-bit 4:2:0 bi-planar (`420YpCbCr8BiPlanar*`).
    public static let nv12 = Self(index: 0)
    /// 10-bit 4:2:0 bi-planar (`420YpCbCr10BiPlanar*`).
    public static let p010 = Self(index: 1)
    /// 8-bit 4:2:2 bi-planar (`422YpCbCr8BiPlanar*`).
    public static let nv16 = Self(index: 2)
    /// 10-bit 4:2:2 bi-planar (`422YpCbCr10BiPlanar*`).
    public static let p210 = Self(index: 3)
    /// 8-bit 4:4:4 bi-planar (`444YpCbCr8BiPlanar*`).
    public static let nv24 = Self(index: 4)
    /// 10-bit 4:4:4 bi-planar (`444YpCbCr10BiPlanar*`).
    public static let p410 = Self(index: 5)
    /// 8-bit luma only (`OneComponent8`, `L008`).
    public static let gray = Self(index: 6)
    /// 10-bit luma only (`OneComponent10`, `L010`).
    public static let gray10 = Self(index: 7)
    /// 8-bit 4:2:0 three-plane (`420YpCbCr8Planar*`, `y420` / `f420`), FFmpeg's `yuv420p`.
    public static let yuv420p = Self(index: 8)
    /// 8-bit 4:2:2 three-plane (Flow's `Fy22`), FFmpeg's `yuv422p`.
    public static let yuv422p = Self(index: 9)
    /// 8-bit 4:4:4 three-plane (Flow's `Fy44`), FFmpeg's `yuv444p`.
    public static let yuv444p = Self(index: 10)
    /// 10-bit 4:2:0 three-plane, in the low bits of 16-bit samples (Flow's `Fx20`), FFmpeg's `yuv420p10le`.
    public static let yuv420p10 = Self(index: 11)
    /// 10-bit 4:2:2 three-plane, low bits (Flow's `Fx22`), FFmpeg's `yuv422p10le`.
    public static let yuv422p10 = Self(index: 12)
    /// 10-bit 4:4:4 three-plane, low bits (Flow's `Fx44`), FFmpeg's `yuv444p10le`.
    public static let yuv444p10 = Self(index: 13)
    /// 8-bit G, B, R planes (Flow's `Fg44`), FFmpeg's `gbrp`.
    public static let gbrp = Self(index: 14)
    /// 10-bit G, B, R planes, low bits (Flow's `Fh44`), FFmpeg's `gbrp10le`.
    public static let gbrp10 = Self(index: 15)
    /// 12-bit 4:2:0 three-plane, low bits (Flow's `Fw20`), FFmpeg's `yuv420p12le`.
    public static let yuv420p12 = Self(index: 16)
    /// 12-bit 4:2:2 three-plane, low bits (Flow's `Fw22`), FFmpeg's `yuv422p12le`.
    public static let yuv422p12 = Self(index: 17)
    /// 12-bit 4:4:4 three-plane, low bits (Flow's `Fw44`), FFmpeg's `yuv444p12le`.
    public static let yuv444p12 = Self(index: 18)
    /// 12-bit G, B, R planes, low bits (Flow's `Fi44`), FFmpeg's `gbrp12le`.
    public static let gbrp12 = Self(index: 19)
    /// 10-bit luma only, low bits (Flow's `Fx00`), FFmpeg's `gray10le`, whose name it keeps: `gray10` has them in the high
    /// bits.
    public static let gray10le = Self(index: 20)
    /// 12-bit luma only, low bits (Flow's `Fw00`), FFmpeg's `gray12le`.
    public static let gray12le = Self(index: 21)
    /// 16-bit 4:2:2 bi-planar (`422YpCbCr16BiPlanarVideoRange`, `sv22`), ProRes 422's native output.
    public static let p216 = Self(index: 22)
    /// 16-bit 4:4:4 bi-planar (`444YpCbCr16BiPlanarVideoRange`, `sv44`), ProRes 4444's native output without alpha.
    public static let p416 = Self(index: 23)

    /// Every format the core describes.
    public static let allCases: [Self] = properties.indices.map { Self(index: UInt8($0)) }

    /// Short name, e.g. `nv12`; how plans and statistics show the format.
    public var name: String { row.name }
    public var planeLayout: PlaneLayout { row.planeLayout }
    /// `nil` without chroma planes, or for RGB.
    public var chromaSubsampling: ChromaSubsampling? { row.chromaSubsampling }
    public var colorModel: ColorModel { row.colorModel }
    public var bitDepth: Int { row.bitDepth }
    public var alignment: SampleAlignment { row.alignment }

    public var description: String { name }

    /// Bytes per sample: the bit depth rounded up to whole bytes.
    public var bytesPerSample: Int { (bitDepth + 7) / 8 }

    /// Size of plane `index` for a picture of `size`.
    public func planeSize(_ index: Int, for size: PixelSize) -> PixelSize {
        guard planeLayout.isChroma(plane: index), let chromaSubsampling else { return size }
        return chromaSubsampling.chromaSize(for: size)
    }

    /// Bytes of plane `index` for a picture of `size`, ignoring row padding.
    public func byteCount(ofPlane index: Int, for size: PixelSize) -> Int {
        planeSize(index, for: size).area * planeLayout.components(ofPlane: index) * bytesPerSample
    }

    /// Bytes of all planes for a picture of `size`, ignoring row padding.
    public func byteCount(for size: PixelSize) -> Int {
        var bytes = 0
        for plane in 0..<planeLayout.planeCount {
            bytes += byteCount(ofPlane: plane, for: size)
        }
        return bytes
    }

    /// `nil` for layouts the core does not describe yet.
    public init?(cvPixelFormat: OSType) {
        // Linear scan: runtimes call it on texture cache misses, not per frame.
        guard let index = Self.properties.firstIndex(where: { $0.cvLimited == cvPixelFormat || $0.cvFull == cvPixelFormat }) else {
            return nil
        }
        self.init(index: UInt8(index))
    }

    /// `nil` for unknown names.
    public init?(name: String) {
        guard let index = Self.properties.firstIndex(where: { $0.name == name }) else { return nil }
        self.init(index: UInt8(index))
    }

    /// The planar layout software decoders write at `bitDepth`, samples in the low bits: Y'CbCr in three planes of
    /// `subsampling` (luma alone for `nil`), or G, B, R in three planes (`subsampling` `nil`); `nil` if Flow has none
    /// (e.g. 14-bit).
    public init?(planar subsampling: ChromaSubsampling?, bitDepth: Int, colorModel: ColorModel = .yCbCr) {
        let layout: PlaneLayout = subsampling == nil && colorModel == .yCbCr ? .luma : .triPlanar
        // A full byte has no alignment, so the 8-bit layouts match.
        guard let index = Self.properties.firstIndex(where: {
            $0.planeLayout == layout && $0.chromaSubsampling == subsampling && $0.colorModel == colorModel
                && $0.bitDepth == bitDepth && (bitDepth % 8 == 0 || $0.alignment == .low)
        }) else { return nil }
        self.init(index: UInt8(index))
    }

    /// Describes Flow's custom types to CoreVideo on first use, so buffers made with the result have their planes.
    public func cvPixelFormat(range: ColorRange) -> OSType {
        if row.isCustom { _ = Self.registered }
        return switch range {
        case .limited: row.cvLimited
        case .full: row.cvFull
        }
    }
}

extension ChromaSubsampling {
    /// `nil` for sources no bi-planar layout can hold as is (monochrome, which has the luma layouts; 4:1:1, 4:4:0, ...).
    public init?(_ format: ChromaFormat) {
        switch format {
        case .yuv420: self = .yuv420
        case .yuv422: self = .yuv422
        case .yuv444: self = .yuv444
        default: return nil
        }
    }
}
