import FlowMedia

/// mpv's names and JSON for Flow's media descriptions, so mpv clients read them as they read mpv's.
enum MPVFormat {
    /// mpv `video-params`, the members SVP reads; mpv omits what is unknown.
    static func videoParams(_ format: VideoFormat) -> [String: Any] {
        let color = format.color.resolved(for: format.size)
        let par = format.geometry.pixelAspectRatio
        var params: [String: Any] = [
            "w": format.size.width,
            "h": format.size.height,
            "par": Double(par.numerator) / Double(par.denominator),
            "colorlevels": color.range == .full ? "full" : "limited",
        ]
        params["pixelformat"] = pixelFormat(format)
        params["colormatrix"] = matrix(color.matrix)
        params["primaries"] = primaries(color.primaries)
        params["gamma"] = gamma(color.transfer)
        return params
    }

    /// FFmpeg's software format names, as mpv reports them: `yuv420p`, `yuv420p10`.
    static func pixelFormat(_ format: VideoFormat) -> String? {
        let depth = format.bitDepth > 8 ? "\(format.bitDepth)" : ""
        switch format.chromaFormat {
        case .monochrome: return format.bitDepth > 8 ? "gray\(format.bitDepth)" : "gray"
        case .subsampled(1, 1): return "yuv420p" + depth
        case .subsampled(1, 0): return "yuv422p" + depth
        case .subsampled(0, 0): return "yuv444p" + depth
        case .subsampled(2, 0): return "yuv411p" + depth
        case .subsampled(0, 1): return "yuv440p" + depth
        default: return nil
        }
    }

    /// mpv `video-codec`: FFmpeg's long name, which SVP reads the codec from.
    static func codecName(_ codec: CodecID) -> String {
        switch codec.rawValue {
        case "h264": "H.264 / AVC / MPEG-4 AVC / MPEG-4 part 10"
        case "hevc": "H.265 / HEVC (High Efficiency Video Coding)"
        case "av1": "Alliance for Open Media AV1"
        case "vp9": "Google VP9"
        case "vp8": "On2 VP8"
        case "mpeg2video": "MPEG-2 video"
        case "mpeg4": "MPEG-4 part 2"
        case "vc1": "SMPTE VC-1"
        case "prores": "Apple ProRes (iCodec Pro)"
        default: codec.rawValue
        }
    }

    private static func matrix(_ matrix: MatrixCoefficients) -> String? {
        switch matrix {
        case .bt709: "bt.709"
        case .smpte170m, .bt470bg: "bt.601"
        case .bt2020NCL: "bt.2020-ncl"
        case .bt2020CL: "bt.2020-cl"
        case .smpte240m: "smpte-240m"
        case .ycgco: "ycgco"
        case .identity: "rgb"
        default: nil
        }
    }

    private static func primaries(_ primaries: ColorPrimaries) -> String? {
        switch primaries {
        case .bt709: "bt.709"
        case .smpte170m, .smpte240m: "bt.601-525"
        case .bt470bg: "bt.601-625"
        case .bt470m: "bt.470m"
        case .bt2020: "bt.2020"
        case .smpte431: "dci-p3"
        case .smpte432: "display-p3"
        default: nil
        }
    }

    private static func gamma(_ transfer: TransferCharacteristics) -> String? {
        switch transfer {
        case .bt709, .smpte170m, .bt2020_10, .bt2020_12: "bt.1886"
        case .srgb, .iec61966_2_4: "srgb"
        case .linear: "linear"
        case .gamma22: "gamma2.2"
        case .gamma28: "gamma2.8"
        case .smpte2084: "pq"
        case .aribStdB67: "hlg"
        default: nil
        }
    }
}
