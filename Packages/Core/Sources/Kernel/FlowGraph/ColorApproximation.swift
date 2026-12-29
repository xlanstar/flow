import FlowMedia
import FlowModuleAPI

/// The nearest color the runtime and presenters can express (docs/architecture/rendering.md#built-in-steps,
/// docs/architecture/rendering.md#output-color).
///
/// What they express is in the contract (`DisplayStep.YUVMatrix`, `OutputCapability.colorSpaces`); the
/// approximations are decided here, so every runtime and presenter approximates the same way and the table is
/// golden-tested. They map the contract's values one to one and reject the rest.
enum ColorApproximation {
    /// `matrix`, or the nearest a step can have.
    static func matrix(_ matrix: MatrixCoefficients) -> DisplayStep.YUVMatrix {
        switch matrix {
        // BT.470BG and SMPTE 170M share coefficients; FCC is within 0.004.
        case .smpte170m, .bt470bg, .fcc: .smpte170m
        // ICtCp only comes with BT.2100.
        case .bt2020NCL, .bt2020CL, .ictcp: .bt2020NCL
        case .identity: .identity
        default: .bt709
        }
    }

    /// `matrix(_:)` for frames of `format`: the identity for RGB layouts; H.273 allows it with 4:4:4 alone, so subsampled
    /// or luma-only frames that claim it take BT.709.
    static func matrix(_ matrix: MatrixCoefficients, format: VideoPixelFormat) -> DisplayStep.YUVMatrix {
        if format.colorModel == .rgb { return .identity }
        let step = Self.matrix(matrix)
        return step == .identity && format.chromaSubsampling != .yuv444 ? .bt709 : step
    }

    /// `primaries`, or the nearest with `ColorPrimaries.chromaticities`, for a conversion in linear light (`encode`).
    static func encodable(_ primaries: ColorPrimaries) -> ColorPrimaries {
        if primaries.chromaticities != nil { return primaries }
        return output(primaries: primaries, transfer: .bt709, in: .compositor)?.primaries ?? .bt709
    }

    /// Nearest primaries and transfer function `capability` can tag the drawable with; PQ and HLG stay HDR, so check
    /// `OutputCapability.toneMaps(_:)` first. The fixed table below, then BT.709 primaries, then the first color
    /// space with the same HDR transfer function, or any SDR one; `nil` if there is none.
    static func output(
        primaries: ColorPrimaries,
        transfer: TransferCharacteristics,
        in capability: OutputCapability
    ) -> OutputColorSpace? {
        // Extended linear is the graph's tone mapping output, not a tag for linear sources in 8 or 10 bits.
        if transfer != .linear, capability.canTag(primaries, transfer) { return OutputColorSpace(primaries, transfer) }
        let transfer: TransferCharacteristics = switch transfer {
        case .smpte2084, .aribStdB67, .srgb: transfer
        // BT.601 and BT.2020 use the BT.709 curve; the rest have no color space and are closest to it.
        case .bt709, .unspecified, .gamma22, .gamma28, .smpte170m, .smpte240m, .linear, .log100, .log316,
             .iec61966_2_4, .bt1361, .bt2020_10, .bt2020_12, .smpte428: .bt709
        }
        let primaries: ColorPrimaries = switch primaries {
        case .bt709, .bt2020, .smpte432: primaries
        // DCI-P3 differs from Display P3 only in white point.
        case .smpte431: .smpte432
        // SMPTE 240M uses the SMPTE C primaries; BT.470M is closest to them.
        case .smpte170m, .smpte240m, .bt470m: .smpte170m
        case .bt470bg, .ebu3213: .bt470bg
        case .unspecified, .film, .smpte428: .bt709
        }
        if capability.canTag(primaries, transfer) { return OutputColorSpace(primaries, transfer) }
        // Standard-definition primaries only come with the BT.709 curve; HDR keeps its transfer on BT.709 primaries.
        let fallback = transfer.isHDR ? OutputColorSpace(.bt709, transfer) : OutputColorSpace(primaries, .bt709)
        if capability.colorSpaces.contains(fallback) { return fallback }
        // A PQ or HLG signal must keep its curve; SDR curves differ little.
        return capability.colorSpaces.first { transfer.isHDR ? $0.transfer == transfer : !$0.transfer.isHDR && $0.transfer != .linear }
    }
}
