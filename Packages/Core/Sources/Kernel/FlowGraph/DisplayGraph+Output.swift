import FlowMedia
import FlowModuleAPI

/// Output color and tone mapping route (docs/architecture/rendering.md#output-color).
extension DisplayGraph {
    /// Who tone maps an HDR source (docs/architecture/rendering.md#output-color).
    enum ToneMapRoute {
        /// The compositor, by the drawable's static metadata.
        case compositor
        /// The graph, to the display's current headroom, into extended-range linear Display P3.
        case headroom
        /// The graph, to SDR white, with the sRGB curve.
        case sdr
    }

    /// `nil` for SDR. `render.tonemap` picks the compositor where it tone maps the source, unless it asks for the graph;
    /// the graph maps to the headroom on an EDR display that shows extended range, else to SDR white.
    static func toneMapRoute(
        _ transfer: TransferCharacteristics,
        choice: ToneMapChoice,
        headroom: Double,
        capability: OutputCapability
    ) -> ToneMapRoute? {
        guard transfer.isHDR else { return nil }
        if choice.prefersCompositor, capability.toneMaps(transfer) { return .compositor }
        return headroom > 1 && capability.showsExtendedLinear ? .headroom : .sdr
    }

    /// `route`, or the compositor where the runtime lacks a step of the graph's tone mapping, with that step
    /// (docs/architecture/rendering.md#runtime-interface).
    /// - Throws: `unsupportedStep` where the compositor cannot tone map `transfer` either.
    static func toneMapRoute(
        _ route: ToneMapRoute?,
        _ transfer: TransferCharacteristics,
        capability: OutputCapability,
        supportedSteps: SupportedSteps
    ) throws(DisplayGraphError) -> (ToneMapRoute?, missing: DisplayStep.Kind?) {
        guard let route, route != .compositor,
              let missing = [DisplayStep.Kind.linearize, .toneMap, .encode].first(where: { !supportedSteps.contains($0) })
        else { return (route, nil) }
        guard capability.toneMaps(transfer) else { throw .unsupportedStep(missing) }
        return (.compositor, missing)
    }

    /// The graph's `toneMap` for `route`; `nil` where the compositor tone maps or the source is SDR.
    static func toneMapOperation(
        _ route: ToneMapRoute?,
        transfer: TransferCharacteristics,
        hdr: HDRMetadata?,
        adjustment: DisplayStep.ColorAdjust?
    ) -> DisplayStep.ToneMap? {
        guard let route, route != .compositor else { return nil }
        // The picture's peak after the adjustments, as for the compositor's metadata.
        let peak = sourcePeak(transfer, hdr: hdr)
        return DisplayStep.ToneMap(
            sourcePeak: adjustment.map { min(max($0.peak(after: peak), DisplayStep.sdrWhite), 10_000) } ?? peak,
            targetPeak: route == .headroom ? nil : DisplayStep.sdrWhite
        )
    }

    /// The curve `encode` writes after the graph tone maps (`output(for:...)`): extended linear for a target peak that
    /// follows the headroom, else sRGB.
    static func encoding(after toneMap: DisplayStep.ToneMap) -> DisplayStep.EncodingCurve {
        toneMap.targetPeak == nil ? .linear : .srgb
    }

    /// Drawable format and color (docs/architecture/rendering.md#output-color): the drawable keeps the source's primaries
    /// and transfer function where `capability` can tag them, and HDR goes to the compositor for tone mapping. Where the
    /// graph tone maps (`route`), extended-range linear Display P3 in `rgba16Float`, or the source's primaries with the
    /// sRGB curve.
    static func output(
        for color: ColorInfo,
        bitDepth: Int,
        hdr: HDRMetadata?,
        adjustment: DisplayStep.ColorAdjust? = nil,
        headroom: Double,
        capability: OutputCapability,
        route: ToneMapRoute? = .compositor
    ) throws(DisplayGraphError) -> (pixelFormat: DisplayPixelFormat, color: OutputColor) {
        let isHDR = color.transfer.isHDR
        if route == .headroom {
            let linear = OutputColorSpace.extendedLinearP3
            return (.rgba16Float, OutputColor(primaries: linear.primaries, transfer: linear.transfer, dynamicRange: .extended))
        }
        let toCompositor = isHDR && route == .compositor
        let encodes = isHDR && !toCompositor
        var tagged = ColorApproximation.output(primaries: color.primaries, transfer: encodes ? .srgb : color.transfer, in: capability)
        // `encode` writes the sRGB curve, which the approximation may trade for BT.709's.
        if encodes, tagged?.transfer != .srgb {
            tagged = capability.canTag(.bt709, .srgb) ? OutputColorSpace(.bt709, .srgb) : nil
        }
        guard let tagged else { throw .unsupportedOutput }
        // 10 bits keep the source precision in the same 4 bytes per pixel; PQ and HLG band visibly in 8.
        let pixelFormat = try fixedPointFormat(tenBits: bitDepth > 8 || isHDR, compositorToneMaps: toCompositor, in: capability)
        let output = OutputColor(
            primaries: tagged.primaries,
            transfer: tagged.transfer,
            // EDR costs power, so only HDR on a display that can show it asks for it.
            dynamicRange: toCompositor && headroom > 1 ? .extended : .standard,
            // The compositor follows headroom changes, reference modes, and power state at no pass cost.
            toneMapping: toCompositor ? .compositor(outputMetadata(hdr, transfer: color.transfer, adjustment: adjustment)) : .none
        )
        return (pixelFormat, output)
    }

    /// For `tenBits`, the 10-bit format `capability` shows, else `bgra8Unorm`, which every consumer shows. RGB order
    /// where the compositor tone maps, which takes BGR order slowly; BGR order otherwise, which the display scans out
    /// directly in full screen (docs/architecture/rendering.md#output-color).
    static func fixedPointFormat(
        tenBits: Bool,
        compositorToneMaps: Bool,
        in capability: OutputCapability
    ) throws(DisplayGraphError) -> DisplayPixelFormat {
        if tenBits {
            let preferred: [DisplayPixelFormat] = compositorToneMaps ? [.rgb10a2Unorm, .bgr10a2Unorm] : [.bgr10a2Unorm, .rgb10a2Unorm]
            if let format = preferred.first(where: capability.pixelFormats.contains) { return format }
        }
        guard capability.pixelFormats.contains(.bgra8Unorm) else { throw .unsupportedOutput }
        return .bgra8Unorm
    }

    /// Static metadata of the drawable, not the source (docs/architecture/rendering.md#output-color): HLG carries none, and an
    /// adjustment moves MaxCLL to where it can take the source's peak (`ColorAdjust.peak(after:)`).
    static func outputMetadata(
        _ hdr: HDRMetadata?,
        transfer: TransferCharacteristics,
        adjustment: DisplayStep.ColorAdjust?
    ) -> HDRMetadata {
        guard transfer == .smpte2084 else { return HDRMetadata() }
        var metadata = hdr ?? HDRMetadata()
        guard let adjustment else { return metadata }
        // Kept true though the compositor ignores it (docs/architecture/rendering.md#output-color); at least SDR white,
        // where overlays draw.
        metadata.maxCLL = Int(min(max(adjustment.peak(after: sourcePeak(transfer, hdr: hdr)), DisplayStep.sdrWhite), 10_000).rounded(.up))
        // A non-linear adjustment leaves the frame average unknown.
        metadata.maxFALL = 0
        return metadata
    }

    /// Brightest light to keep: MaxCLL, else the mastering display's peak, else 1000 cd/m², the HDR10 norm and HLG's
    /// nominal display peak (BT.2100).
    static func sourcePeak(_ transfer: TransferCharacteristics, hdr: HDRMetadata?) -> Double {
        var peak = 1000.0
        if transfer == .smpte2084, let hdr {
            if hdr.maxCLL > 0 {
                peak = Double(hdr.maxCLL)
            } else if let luminance = hdr.displayLuminance, luminance.upperBound > 0 {
                peak = luminance.upperBound
            }
        }
        return min(max(peak, DisplayStep.sdrWhite), 10_000)
    }
}
