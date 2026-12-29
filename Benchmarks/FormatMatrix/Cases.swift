import FlowMedia

/// What `docs/codecs.md` promises for a case; decides whether an unsupported result is a regression.
enum Expectation: String, Encodable {
    case supported
    case unsupported
    /// Depends on the chip's hardware decoder (e.g. HEVC 4:2:2 / 4:4:4).
    case hardware
    /// `docs/codecs.md` says nothing either way.
    case undocumented
    /// Drawn by the documented approximation (docs/architecture/rendering.md#output-color,
    /// `Packages/Core/Tests/Kernel/FlowGraphTests/Golden/color-approximation.json`), so its ΔE is by design.
    case approximated
}

enum Group: String, CaseIterable, Encodable {
    case codec = "Codec × pixel format"
    case color = "Color space"
    case range = "Range"
    case chroma = "Chroma location"
    case container = "Container"
}

enum Container: String {
    case mp4, mov, mkv, webm, ts
}

enum Encoder: Hashable {
    case x264
    /// `tag` is the sample entry: `hvc1` (parameter sets in hvcC only) or `hev1` (also in band).
    case x265(tag: String)
    /// prores_ks profile: 0 Proxy, 1 LT, 2 422, 3 HQ, 4 4444, 5 4444 XQ.
    case prores(Int)
    case vp9
    case av1
    case mpeg2
    case mpeg4
    case mjpeg
    case dnxhr

    /// FFmpeg codec descriptor name, as `VideoFormat.codec` and ffprobe report it.
    var codec: String {
        switch self {
        case .x264: "h264"
        case .x265: "hevc"
        case .prores: "prores"
        case .vp9: "vp9"
        case .av1: "av1"
        case .mpeg2: "mpeg2video"
        case .mpeg4: "mpeg4"
        case .mjpeg: "mjpeg"
        case .dnxhr: "dnxhd"
        }
    }
}

/// The color a clip is encoded in (the truth the reference is drawn from) and what it signals.
struct ColorSpec {
    enum Signaling: String {
        /// Bitstream and container.
        case all
        /// Bitstream only (no `colr` box).
        case bitstream
        /// Nothing: the player must guess.
        case none
    }

    var primaries: ColorPrimaries
    var transfer: TransferCharacteristics
    var matrix: MatrixCoefficients
    var range: ColorRange = .limited
    /// Where the encoder put chroma samples; signaled only if `signalsChromaLocation`.
    var chromaLocation: ChromaLocation = .left
    var signalsChromaLocation = false
    var signaling: Signaling = .all
    /// HDR10 static metadata (mastering display, content light level) in the bitstream.
    var hdr10 = false

    static let bt709 = ColorSpec(primaries: .bt709, transfer: .bt709, matrix: .bt709)
    static let bt601 = ColorSpec(primaries: .smpte170m, transfer: .smpte170m, matrix: .smpte170m)
    static let bt2020 = ColorSpec(primaries: .bt2020, transfer: .bt2020_10, matrix: .bt2020NCL)
    static let hdr10 = ColorSpec(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL, hdr10: true)
    static let hlg = ColorSpec(primaries: .bt2020, transfer: .aribStdB67, matrix: .bt2020NCL)
    /// RGB: the identity matrix, full range.
    static let gbr = ColorSpec(primaries: .bt709, transfer: .bt709, matrix: .identity, range: .full)

    func with(_ change: (inout Self) -> Void) -> Self {
        var copy = self
        change(&copy)
        return copy
    }

    var label: String {
        var parts = ["\(Self.name(primaries))/\(Self.name(transfer))/\(Self.name(matrix))", range == .full ? "full" : "limited"]
        if signaling == .none { parts.append("untagged") }
        if signaling == .bitstream { parts.append("no colr") }
        if signalsChromaLocation { parts.append("loc \(chromaLocation.rawValue)") }
        return parts.joined(separator: " · ")
    }

    static func name(_ primaries: ColorPrimaries) -> String {
        switch primaries {
        case .bt709: "709"
        case .bt2020: "2020"
        case .smpte170m: "170M"
        case .bt470bg: "470BG"
        case .bt470m: "470M"
        case .smpte240m: "240M"
        case .smpte431: "DCI-P3"
        case .smpte432: "P3-D65"
        default: primaries.rawValue
        }
    }

    static func name(_ transfer: TransferCharacteristics) -> String {
        switch transfer {
        case .bt709: "709"
        case .bt2020_10: "2020"
        case .smpte170m: "170M"
        case .smpte240m: "240M"
        case .smpte2084: "PQ"
        case .aribStdB67: "HLG"
        case .srgb: "sRGB"
        case .gamma22: "γ2.2"
        case .gamma28: "γ2.8"
        default: transfer.rawValue
        }
    }

    static func name(_ matrix: MatrixCoefficients) -> String {
        switch matrix {
        case .bt709: "709"
        case .bt2020NCL: "2020NCL"
        case .smpte170m: "601"
        case .bt470bg: "470BG"
        case .smpte240m: "240M"
        case .identity: "GBR"
        default: matrix.rawValue
        }
    }
}

/// One clip: how it is made, what it should parse as, and what the docs promise.
struct Case {
    var id: String
    var group: Group
    var title: String
    var encoder: Encoder
    var container: Container
    /// FFmpeg pixel format fed to the encoder.
    var pixelFormat: String
    var color: ColorSpec
    var size = Pattern.size
    var expectation: Expectation

    /// Coded layout: `nil` chroma for RGB. ProRes 4444 is coded in 12 bits whatever the input.
    var layout: (chroma: ChromaFormat?, bitDepth: Int) {
        if case .prores(let profile) = encoder { return (profile >= 4 ? .yuv444 : .yuv422, profile >= 4 ? 12 : 10) }
        return PixelLayout.parse(pixelFormat)
    }

    var isGray: Bool { layout.chroma == .monochrome }
    var isRGB: Bool { layout.chroma == nil }

    var fileName: String { "\(id).\(container.rawValue)" }
}

enum PixelLayout {
    /// `yuv420p10le` → (4:2:0, 10); `gray12le` → (4:0:0, 12); `gbrp` → (nil, 8).
    static func parse(_ name: String) -> (chroma: ChromaFormat?, bitDepth: Int) {
        var bitDepth = 8
        for depth in [9, 10, 12, 14, 16] where name.contains("p\(depth)") || name.hasPrefix("gray\(depth)") {
            bitDepth = depth
        }
        if name.hasPrefix("gray") { return (.monochrome, bitDepth) }
        if name.hasPrefix("gbr") { return (nil, bitDepth) }
        if name.contains("420") { return (.yuv420, bitDepth) }
        if name.contains("422") { return (.yuv422, bitDepth) }
        if name.contains("444") { return (.yuv444, bitDepth) }
        if name.contains("440") { return (.subsampled(log2Horizontal: 0, log2Vertical: 1), bitDepth) }
        if name.contains("411") { return (.subsampled(log2Horizontal: 2, log2Vertical: 0), bitDepth) }
        return (nil, bitDepth)
    }
}

extension Case {
    /// Every case, in sheet order. Expectations follow docs/codecs.md.
    static let all: [Case] = codecs + colors + ranges + chromaLocations + containers

    // swiftlint:disable:next function_parameter_count - One call per case reads as a table.
    private static func make(
        _ id: String, _ group: Group, _ title: String, _ encoder: Encoder, _ pixelFormat: String,
        _ expectation: Expectation, container: Container = .mp4, color: ColorSpec = .bt709, size: PixelSize = Pattern.size
    ) -> Case {
        Case(
            id: id, group: group, title: title, encoder: encoder, container: container, pixelFormat: pixelFormat, color: color,
            size: size, expectation: expectation
        )
    }

    private static let hvc1 = Encoder.x265(tag: "hvc1")

    static let codecs: [Case] = [
        make("h264-420", .codec, "H.264 High 4:2:0 8-bit", .x264, "yuv420p", .supported),
        make("h264-400", .codec, "H.264 High 4:0:0 8-bit", .x264, "gray", .supported),
        make("h264-420-10", .codec, "H.264 High 10 4:2:0", .x264, "yuv420p10le", .unsupported),
        make("h264-422", .codec, "H.264 High 4:2:2 8-bit", .x264, "yuv422p", .unsupported),
        make("h264-422-10", .codec, "H.264 High 4:2:2 10-bit", .x264, "yuv422p10le", .unsupported),
        make("h264-444", .codec, "H.264 High 4:4:4 8-bit", .x264, "yuv444p", .unsupported),
        make("hevc-420", .codec, "HEVC Main 4:2:0 8-bit", hvc1, "yuv420p", .supported),
        make("hevc-420-10", .codec, "HEVC Main 10 4:2:0", hvc1, "yuv420p10le", .supported),
        make("hevc-420-12", .codec, "HEVC Main 12 4:2:0", hvc1, "yuv420p12le", .supported),
        make("hevc-422", .codec, "HEVC RExt 4:2:2 8-bit", hvc1, "yuv422p", .hardware),
        make("hevc-422-10", .codec, "HEVC RExt 4:2:2 10-bit", hvc1, "yuv422p10le", .hardware),
        make("hevc-422-12", .codec, "HEVC RExt 4:2:2 12-bit", hvc1, "yuv422p12le", .supported),
        make("hevc-444", .codec, "HEVC RExt 4:4:4 8-bit", hvc1, "yuv444p", .hardware),
        make("hevc-444-10", .codec, "HEVC RExt 4:4:4 10-bit", hvc1, "yuv444p10le", .hardware),
        make("hevc-444-12", .codec, "HEVC RExt 4:4:4 12-bit", hvc1, "yuv444p12le", .supported),
        make("hevc-400", .codec, "HEVC RExt 4:0:0 8-bit", hvc1, "gray", .supported),
        make("hevc-400-10", .codec, "HEVC RExt 4:0:0 10-bit", hvc1, "gray10le", .supported),
        make("hevc-400-12", .codec, "HEVC RExt 4:0:0 12-bit", hvc1, "gray12le", .supported),
        make("h264-gbr", .codec, "H.264 High 4:4:4 Predictive RGB", .x264, "gbrp", .supported, color: .gbr),
        make("hevc-gbr", .codec, "HEVC RExt GBR 4:4:4 (RGB)", hvc1, "gbrp", .supported, color: .gbr),
        make("hevc-gbr-10", .codec, "HEVC RExt GBR 4:4:4 10-bit (RGB)", hvc1, "gbrp10le", .supported, color: .gbr),
        make("hevc-gbr-12", .codec, "HEVC RExt GBR 4:4:4 12-bit (RGB)", hvc1, "gbrp12le", .supported, color: .gbr),
        make("prores-proxy", .codec, "ProRes 422 Proxy", .prores(0), "yuv422p10le", .supported, container: .mov),
        make("prores-lt", .codec, "ProRes 422 LT", .prores(1), "yuv422p10le", .supported, container: .mov),
        make("prores-422", .codec, "ProRes 422", .prores(2), "yuv422p10le", .supported, container: .mov),
        make("prores-hq", .codec, "ProRes 422 HQ", .prores(3), "yuv422p10le", .supported, container: .mov),
        make("prores-4444", .codec, "ProRes 4444", .prores(4), "yuv444p10le", .supported, container: .mov),
        make("prores-4444-alpha", .codec, "ProRes 4444 + alpha", .prores(4), "yuva444p10le", .supported, container: .mov),
        make("prores-xq", .codec, "ProRes 4444 XQ", .prores(5), "yuv444p10le", .supported, container: .mov),
        make("vp9-420", .codec, "VP9 Profile 0 4:2:0 8-bit", .vp9, "yuv420p", .supported),
        make("vp9-420-10", .codec, "VP9 Profile 2 4:2:0 10-bit", .vp9, "yuv420p10le", .supported),
        make("vp9-420-12", .codec, "VP9 Profile 2 4:2:0 12-bit", .vp9, "yuv420p12le", .supported),
        make("vp9-422", .codec, "VP9 Profile 1 4:2:2 8-bit", .vp9, "yuv422p", .unsupported),
        make("vp9-444", .codec, "VP9 Profile 1 4:4:4 8-bit", .vp9, "yuv444p", .unsupported),
        make("vp9-444-10", .codec, "VP9 Profile 3 4:4:4 10-bit", .vp9, "yuv444p10le", .unsupported),
        make("vp9-gbr", .codec, "VP9 Profile 1 RGB", .vp9, "gbrp", .supported, color: .gbr),
        make("vp9-gbr-10", .codec, "VP9 Profile 3 RGB 10-bit", .vp9, "gbrp10le", .supported, color: .gbr),
        make("av1-420", .codec, "AV1 Main 4:2:0 8-bit", .av1, "yuv420p", .supported),
        make("av1-420-10", .codec, "AV1 Main 4:2:0 10-bit", .av1, "yuv420p10le", .supported),
        make("mpeg2", .codec, "MPEG-2 4:2:0", .mpeg2, "yuv420p", .unsupported),
        make("mpeg4", .codec, "MPEG-4 Part 2 4:2:0", .mpeg4, "yuv420p", .unsupported),
        make(
            "mjpeg", .codec, "Motion JPEG 4:2:2", .mjpeg, "yuv422p", .unsupported, container: .mov,
            color: ColorSpec.bt709.with { $0.range = .full }
        ),
        make("dnxhr", .codec, "DNxHR HQ 4:2:2", .dnxhr, "yuv422p", .unsupported, container: .mov),
    ]

    static let colors: [Case] = [
        make("bt601-ntsc", .color, "BT.601 525 (SMPTE 170M)", .x264, "yuv420p", .supported, color: .bt601),
        make(
            "bt601-pal", .color, "BT.601 625 (BT.470BG)", .x264, "yuv420p", .supported,
            color: ColorSpec(primaries: .bt470bg, transfer: .smpte170m, matrix: .bt470bg)
        ),
        make(
            "smpte240m", .color, "SMPTE 240M", .x264, "yuv420p", .undocumented,
            color: ColorSpec(primaries: .smpte240m, transfer: .smpte240m, matrix: .smpte240m)
        ),
        make(
            "bt470m", .color, "BT.470M γ2.2 (FCC)", .x264, "yuv420p", .approximated,
            color: ColorSpec(primaries: .bt470m, transfer: .gamma22, matrix: .fcc)
        ),
        make(
            "srgb", .color, "BT.709 primaries, sRGB transfer", .x264, "yuv420p", .supported,
            color: ColorSpec(primaries: .bt709, transfer: .srgb, matrix: .bt709)
        ),
        make(
            "p3-d65", .color, "Display P3 (P3-D65, 709 transfer)", hvc1, "yuv420p10le", .supported,
            color: ColorSpec(primaries: .smpte432, transfer: .bt709, matrix: .bt709)
        ),
        make(
            "dci-p3", .color, "DCI-P3 primaries (approximated)", hvc1, "yuv420p10le", .approximated,
            color: ColorSpec(primaries: .smpte431, transfer: .bt709, matrix: .bt709)
        ),
        make("bt2020", .color, "BT.2020 SDR", hvc1, "yuv420p10le", .supported, color: .bt2020),
        make("hdr10", .color, "HDR10 (BT.2020 PQ + metadata)", hvc1, "yuv420p10le", .supported, color: .hdr10),
        make(
            "pq-nometa", .color, "BT.2020 PQ without metadata", hvc1, "yuv420p10le", .supported,
            color: ColorSpec.hdr10.with { $0.hdr10 = false }
        ),
        make("hlg", .color, "HLG (BT.2020)", hvc1, "yuv420p10le", .supported, color: .hlg),
        make(
            "p3-pq", .color, "P3-D65 PQ", hvc1, "yuv420p10le", .supported,
            color: ColorSpec(primaries: .smpte432, transfer: .smpte2084, matrix: .bt2020NCL)
        ),
        make("vp9-hdr10", .color, "VP9 Profile 2 BT.2020 PQ", .vp9, "yuv420p10le", .supported, color: ColorSpec.hdr10.with { $0.hdr10 = false }),
        make("vp9-hlg", .color, "VP9 Profile 2 HLG", .vp9, "yuv420p10le", .supported, color: .hlg),
        make("prores-601", .color, "ProRes 422 HQ BT.601", .prores(3), "yuv422p10le", .supported, container: .mov, color: .bt601),
        make(
            "prores-pq", .color, "ProRes 422 HQ BT.2020 PQ", .prores(3), "yuv422p10le", .supported, container: .mov,
            color: ColorSpec.hdr10.with { $0.hdr10 = false }
        ),
        make("prores-hlg", .color, "ProRes 422 HQ HLG", .prores(3), "yuv422p10le", .supported, container: .mov, color: .hlg),
        make(
            "untagged-sd", .color, "Untagged SD (encoded BT.601)", .x264, "yuv420p", .supported,
            color: ColorSpec.bt601.with { $0.signaling = .none }
        ),
        make(
            "untagged-hd", .color, "Untagged 720p (encoded BT.709)", .x264, "yuv420p", .supported,
            color: ColorSpec.bt709.with { $0.signaling = .none }, size: PixelSize(width: 1280, height: 720)
        ),
        make(
            "vui-only", .color, "BT.709 in SPS VUI only (no colr)", .x264, "yuv420p", .supported,
            color: ColorSpec.bt709.with { $0.signaling = .bitstream }
        ),
        make(
            "hevc-untagged-10", .color, "Untagged HEVC 10-bit SD", hvc1, "yuv420p10le", .supported,
            color: ColorSpec.bt601.with { $0.signaling = .none }
        ),
    ]

    static let ranges: [Case] = [
        make("h264-full", .range, "H.264 BT.709 full range", .x264, "yuv420p", .supported, color: ColorSpec.bt709.with { $0.range = .full }),
        make("hevc10-full", .range, "HEVC 10-bit BT.709 full range", hvc1, "yuv420p10le", .supported, color: ColorSpec.bt709.with { $0.range = .full }),
        make("hdr10-full", .range, "HEVC PQ full range", hvc1, "yuv420p10le", .supported, color: ColorSpec.hdr10.with { $0.range = .full }),
        make("hevc444-full", .range, "HEVC 4:4:4 10-bit full range", hvc1, "yuv444p10le", .hardware, color: ColorSpec.bt709.with { $0.range = .full }),
        make("vp9-full", .range, "VP9 BT.709 full range", .vp9, "yuv420p", .supported, color: ColorSpec.bt709.with { $0.range = .full }),
        make("h264-400-full", .range, "H.264 4:0:0 full range", .x264, "gray", .supported, color: ColorSpec.bt709.with { $0.range = .full }),
        make("hevc-400-10-full", .range, "HEVC 4:0:0 10-bit full range", hvc1, "gray10le", .supported, color: ColorSpec.bt709.with { $0.range = .full }),
    ]

    static let chromaLocations: [Case] = [ChromaLocation.left, .center, .topLeft].flatMap { location in
        [
            make(
                "h264-loc-\(location.rawValue)", .chroma, "H.264 4:2:0 siting \(location.rawValue)", .x264, "yuv420p", .supported,
                color: ColorSpec.bt709.with {
                    $0.chromaLocation = location
                    $0.signalsChromaLocation = true
                }
            ),
            make(
                "hevc-loc-\(location.rawValue)", .chroma, "HEVC PQ 4:2:0 siting \(location.rawValue)", hvc1, "yuv420p10le", .supported,
                color: ColorSpec.hdr10.with {
                    $0.chromaLocation = location
                    $0.signalsChromaLocation = true
                }
            ),
        ]
    }

    static let containers: [Case] = [
        make("mov-h264", .container, "H.264 in QuickTime (.mov)", .x264, "yuv420p", .supported, container: .mov),
        make("hevc-hev1", .container, "HEVC hev1 (in-band parameter sets)", .x265(tag: "hev1"), "yuv420p10le", .undocumented),
        make("mkv-h264", .container, "H.264 in Matroska", .x264, "yuv420p", .unsupported, container: .mkv),
        make("webm-vp9", .container, "VP9 in WebM", .vp9, "yuv420p", .unsupported, container: .webm),
        make("ts-h264", .container, "H.264 in MPEG-TS", .x264, "yuv420p", .unsupported, container: .ts),
    ]
}
