import CoreGraphics
import CoreVideo
import FlowMedia
import FlowModuleAPI
import Foundation
import QuartzCore

/// `OutputColor` → `CAMetalLayer` color properties (docs/architecture/rendering.md#output-color).
///
/// One color space per color of the presenters' `OutputCapability`, the ones `FlowGraph` resolves to; anything else is
/// an unsupported plan, so nothing is approximated here.
enum LayerFormat {
    /// A named `CGColorSpace`.
    case named(CFString)
    /// CoreVideo primaries with the BT.709 transfer function, for primaries without a named `CGColorSpace`.
    case video(primaries: CFString)

    init(_ color: OutputColor) throws(MetalError) {
        self = switch (color.primaries, color.transfer) {
        case (.bt709, .bt709): .named(CGColorSpace.itur_709)
        case (.bt709, .srgb): .named(CGColorSpace.sRGB)
        case (.bt709, .smpte2084): .named(CGColorSpace.itur_709_PQ)
        case (.bt709, .aribStdB67): .named(CGColorSpace.itur_709_HLG)
        case (.bt2020, .bt709): .named(CGColorSpace.itur_2020)
        case (.bt2020, .srgb): .named(CGColorSpace.itur_2020_sRGBGamma)
        case (.bt2020, .smpte2084): .named(CGColorSpace.itur_2100_PQ)
        case (.bt2020, .aribStdB67): .named(CGColorSpace.itur_2100_HLG)
        case (.smpte432, .bt709): .video(primaries: kCVImageBufferColorPrimaries_P3_D65)
        case (.smpte432, .srgb): .named(CGColorSpace.displayP3)
        case (.smpte432, .smpte2084): .named(CGColorSpace.displayP3_PQ)
        case (.smpte432, .aribStdB67): .named(CGColorSpace.displayP3_HLG)
        // The graph's tone mapping to the headroom; EDR's native format, 1 = SDR white.
        case (.smpte432, .linear): .named(CGColorSpace.extendedLinearDisplayP3)
        case (.smpte170m, .bt709): .video(primaries: kCVImageBufferColorPrimaries_SMPTE_C)
        case (.bt470bg, .bt709): .video(primaries: kCVImageBufferColorPrimaries_EBU_3213)
        // Not in the capability; `PresenterTests` keeps the cases above in step with it.
        default: throw .unsupportedPlan("output color \(color.primaries) \(color.transfer)")
        }
    }

    /// Color space of the shader output, which keeps the source primaries and transfer function.
    ///
    /// Tagging the layer lets the system compositor convert to the display gamut, which costs no extra pass.
    var colorSpace: CGColorSpace? {
        switch self {
        case .named(let name):
            return CGColorSpace(name: name)
        case .video(let primaries):
            // The same color space AVFoundation uses for such video.
            let attachments = [
                kCVImageBufferColorPrimariesKey: primaries,
                kCVImageBufferTransferFunctionKey: kCVImageBufferTransferFunction_ITU_R_709_2,
            ] as CFDictionary
            return CVImageBufferCreateColorSpaceFromAttachments(attachments)?.takeRetainedValue()
        }
    }

    /// Whether the compositor may tone map; `.none` forbids it, so a signal already in range is never mapped twice.
    static func toneMapMode(for color: OutputColor) -> CALayer.ToneMapMode {
        if case .compositor = color.toneMapping { .automatic } else { .never }
    }

    /// What the compositor tone maps with; `nil` when it must not.
    static func edrMetadata(for color: OutputColor) -> CAEDRMetadata? {
        guard case .compositor(let metadata) = color.toneMapping else { return nil }
        if color.transfer == .aribStdB67 { return CAEDRMetadata.hlg }
        // Normalized drawables imply a 10,000 cd/m² scale; stated anyway so the value is not a magic default.
        return CAEDRMetadata.hdr10(
            displayInfo: displayColorVolume(metadata),
            contentInfo: contentLightLevelInfo(metadata),
            opticalOutputScale: 10_000
        )
    }

    /// ISO/IEC 23008-2 D.2.28 mastering display colour volume: 24 big-endian bytes, primaries in G, B, R order;
    /// `nil` (system defaults) without a mastering luminance.
    static func displayColorVolume(_ metadata: HDRMetadata) -> Data? {
        guard let luminance = metadata.displayLuminance else { return nil }
        // Only the luminance signaled: BT.2020 primaries and D65, the HDR10 mastering defaults.
        guard let points = metadata.displayPrimaries.count == 4 ? metadata.displayPrimaries : ColorPrimaries.bt2020.chromaticities else {
            return nil
        }
        var data = Data(capacity: 24)
        for point in [points[1], points[2], points[0], points[3]] {
            // Units of 0.00002.
            append(UInt16(clamping: Int((point.x * 50_000).rounded())), to: &data)
            append(UInt16(clamping: Int((point.y * 50_000).rounded())), to: &data)
        }
        // Units of 0.0001 cd/m².
        append(UInt32(clamping: Int((luminance.upperBound * 10_000).rounded())), to: &data)
        append(UInt32(clamping: Int((luminance.lowerBound * 10_000).rounded())), to: &data)
        return data
    }

    /// ISO/IEC 23008-2 D.2.35 content light level information: MaxCLL, MaxFALL as big-endian `UInt16`;
    /// `nil` (system defaults) if both are unknown.
    static func contentLightLevelInfo(_ metadata: HDRMetadata) -> Data? {
        guard metadata.maxCLL > 0 || metadata.maxFALL > 0 else { return nil }
        var data = Data(capacity: 4)
        append(UInt16(clamping: metadata.maxCLL), to: &data)
        append(UInt16(clamping: metadata.maxFALL), to: &data)
        return data
    }

    private static func append(_ value: some FixedWidthInteger, to data: inout Data) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }
}
