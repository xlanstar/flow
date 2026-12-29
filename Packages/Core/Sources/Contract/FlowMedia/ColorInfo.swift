/// Color description of a video stream or frame (ITU-T H.273 code points).
///
/// Decoders fill it from the bitstream or container and never convert colors (docs/architecture/engine.md#core-protocols).
// Encodable only, for MCP, like `PlayerTrack`.
public struct ColorInfo: Sendable, Equatable, Encodable {
    public var primaries: ColorPrimaries
    public var transfer: TransferCharacteristics
    public var matrix: MatrixCoefficients
    public var range: ColorRange
    public var chromaLocation: ChromaLocation

    public init(
        primaries: ColorPrimaries = .unspecified,
        transfer: TransferCharacteristics = .unspecified,
        matrix: MatrixCoefficients = .unspecified,
        range: ColorRange = .limited,
        chromaLocation: ChromaLocation = .unspecified
    ) {
        self.primaries = primaries
        self.transfer = transfer
        self.matrix = matrix
        self.range = range
        self.chromaLocation = chromaLocation
    }

    /// BT.709 SDR, limited range, left chroma siting.
    public static let bt709 = ColorInfo(primaries: .bt709, transfer: .bt709, matrix: .bt709, range: .limited, chromaLocation: .left)

    /// Replaces unspecified fields with the de facto defaults for a frame of `size` (BT.601 for SD, BT.709 otherwise).
    public func resolved(for size: PixelSize) -> ColorInfo {
        let isSD = size.width <= 1024 && size.height <= 576
        var result = self
        if result.matrix == .unspecified { result.matrix = isSD ? .smpte170m : .bt709 }
        if result.primaries == .unspecified { result.primaries = isSD ? (size.height == 576 ? .bt470bg : .smpte170m) : .bt709 }
        if result.transfer == .unspecified { result.transfer = .bt709 }
        if result.chromaLocation == .unspecified { result.chromaLocation = .left }
        return result
    }
}

/// H.273 `ColourPrimaries`.
public enum ColorPrimaries: String, Sendable, Hashable, Encodable, CaseIterable {
    case bt709, unspecified, bt470m, bt470bg, smpte170m, smpte240m, film, bt2020, smpte428, smpte431, smpte432, ebu3213

    public init(h273 code: Int) {
        self = Self.allCases.first { $0.h273 == code } ?? .unspecified
    }

    public var h273: Int {
        switch self {
        case .bt709: 1
        case .unspecified: 2
        case .bt470m: 4
        case .bt470bg: 5
        case .smpte170m: 6
        case .smpte240m: 7
        case .film: 8
        case .bt2020: 9
        case .smpte428: 10
        case .smpte431: 11
        case .smpte432: 12
        case .ebu3213: 22
        }
    }

    /// Red, green, and blue primaries, then the white point, as CIE 1931 xy (the layout of
    /// `HDRMetadata.displayPrimaries`); `nil` for primaries no output has (`OutputColorSpace.standard`).
    public var chromaticities: [SIMD2<Double>]? {
        let d65 = SIMD2(0.3127, 0.3290)
        return switch self {
        case .bt709: [SIMD2(0.64, 0.33), SIMD2(0.30, 0.60), SIMD2(0.15, 0.06), d65]
        case .bt2020: [SIMD2(0.708, 0.292), SIMD2(0.170, 0.797), SIMD2(0.131, 0.046), d65]
        case .smpte432: [SIMD2(0.680, 0.320), SIMD2(0.265, 0.690), SIMD2(0.150, 0.060), d65]
        case .smpte170m: [SIMD2(0.630, 0.340), SIMD2(0.310, 0.595), SIMD2(0.155, 0.070), d65]
        case .bt470bg: [SIMD2(0.64, 0.33), SIMD2(0.29, 0.60), SIMD2(0.15, 0.06), d65]
        default: nil
        }
    }
}

/// H.273 `TransferCharacteristics`.
public enum TransferCharacteristics: String, Sendable, Hashable, Encodable, CaseIterable {
    case bt709, unspecified, gamma22, gamma28, smpte170m, smpte240m, linear, log100, log316
    case iec61966_2_4, bt1361, srgb, bt2020_10, bt2020_12
    /// PQ (HDR10).
    case smpte2084
    case smpte428
    /// HLG.
    case aribStdB67

    public init(h273 code: Int) {
        self = Self.allCases.first { $0.h273 == code } ?? .unspecified
    }

    public var h273: Int {
        switch self {
        case .bt709: 1
        case .unspecified: 2
        case .gamma22: 4
        case .gamma28: 5
        case .smpte170m: 6
        case .smpte240m: 7
        case .linear: 8
        case .log100: 9
        case .log316: 10
        case .iec61966_2_4: 11
        case .bt1361: 12
        case .srgb: 13
        case .bt2020_10: 14
        case .bt2020_12: 15
        case .smpte2084: 16
        case .smpte428: 17
        case .aribStdB67: 18
        }
    }

    /// PQ or HLG.
    public var isHDR: Bool { self == .smpte2084 || self == .aribStdB67 }
}

/// H.273 `MatrixCoefficients`.
public enum MatrixCoefficients: String, Sendable, Hashable, Encodable, CaseIterable {
    /// RGB / GBR; no YUV conversion.
    case identity
    case bt709, unspecified, fcc, bt470bg, smpte170m, smpte240m, ycgco
    case bt2020NCL, bt2020CL, smpte2085, chromaDerivedNCL, chromaDerivedCL, ictcp

    public init(h273 code: Int) {
        self = Self.allCases.first { $0.h273 == code } ?? .unspecified
    }

    public var h273: Int {
        switch self {
        case .identity: 0
        case .bt709: 1
        case .unspecified: 2
        case .fcc: 4
        case .bt470bg: 5
        case .smpte170m: 6
        case .smpte240m: 7
        case .ycgco: 8
        case .bt2020NCL: 9
        case .bt2020CL: 10
        case .smpte2085: 11
        case .chromaDerivedNCL: 12
        case .chromaDerivedCL: 13
        case .ictcp: 14
        }
    }
}

/// Quantization range.
public enum ColorRange: String, Sendable, Hashable, Encodable, CaseIterable {
    /// Video / studio range (16–235 for 8-bit).
    case limited
    /// Full / PC range.
    case full
}

/// H.273 `Chroma420SampleLocType`.
public enum ChromaLocation: String, Sendable, Hashable, Encodable, CaseIterable {
    case left, center, topLeft, top, bottomLeft, bottom, unspecified

    /// `nil` → `.unspecified`.
    public init(h273 code: Int?) {
        self = code.flatMap { code in Self.allCases.first { $0.h273 == code } } ?? .unspecified
    }

    public var h273: Int? {
        switch self {
        case .left: 0
        case .center: 1
        case .topLeft: 2
        case .top: 3
        case .bottomLeft: 4
        case .bottom: 5
        case .unspecified: nil
        }
    }
}
