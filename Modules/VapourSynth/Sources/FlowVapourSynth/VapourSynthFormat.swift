import CVapourSynth
import FlowModuleAPI

/// Frame layouts on either side of a VapourSynth segment.
enum VapourSynthFormat {
    /// Input layouts, preferred first: three-plane ones copy row by row, bi-planar ones split CbCr while copying.
    static let inputs: [VideoPixelFormat] = [
        .yuv420p, .yuv420p10, .yuv422p, .yuv422p10, .yuv444p, .yuv444p10, .nv12, .p010, .nv16, .p210, .nv24, .p410,
    ]

    /// The output layouts, as `PlaneCopy` writes them: three-plane Y'CbCr, and G, B, R planes from VapourSynth's R, G, B.
    private static let outputs: [VideoPixelFormat] = [
        .yuv420p, .yuv422p, .yuv444p, .yuv420p10, .yuv422p10, .yuv444p10, .gbrp, .gbrp10, .gbrp12,
    ]

    /// VapourSynth's YUV format with `layout`'s bit depth and subsampling.
    static func videoFormat(of layout: VideoPixelFormat, api: UnsafePointer<VSAPI>, core: OpaquePointer) -> VSVideoFormat? {
        guard let subsampling = layout.chromaSubsampling else { return nil }
        var format = VSVideoFormat()
        let made = api.pointee.queryVideoFormat(
            &format, Int32(cfYUV.rawValue), Int32(stInteger.rawValue), Int32(layout.bitDepth),
            Int32(subsampling.horizontalFactor.trailingZeroBitCount), Int32(subsampling.verticalFactor.trailingZeroBitCount), core
        )
        return made != 0 ? format : nil
    }

    /// The output layout of `format`; `nil` when the output must be converted first.
    static func layout(of format: VSVideoFormat) -> VideoPixelFormat? {
        guard format.sampleType == Int32(stInteger.rawValue), let model = colorModel(of: format) else { return nil }
        return outputs.first { layout in
            let subsampling = layout.chromaSubsampling ?? .yuv444
            return layout.colorModel == model && layout.bitDepth == format.bitsPerSample
                && subsampling.horizontalFactor.trailingZeroBitCount == format.subSamplingW
                && subsampling.verticalFactor.trailingZeroBitCount == format.subSamplingH
        }
    }

    /// The output layout `format` converts to. RGB stays RGB: 9- and 10-bit integers become `gbrp10`, deeper ones and
    /// floats `gbrp12`. Others become Y'CbCr of the same subsampling, or 4:2:0 for gray; 8-bit integers stay 8-bit,
    /// everything else becomes 10-bit.
    static func conversion(of format: VSVideoFormat) -> VideoPixelFormat {
        let isInteger = format.sampleType == Int32(stInteger.rawValue)
        if format.colorFamily == Int32(cfRGB.rawValue) {
            guard isInteger, format.bitsPerSample <= 10 else { return .gbrp12 }
            return format.bitsPerSample <= 8 ? .gbrp : .gbrp10
        }
        let eightBit = isInteger && format.bitsPerSample == 8
        let subsampling: ChromaSubsampling = switch (format.colorFamily, format.subSamplingW, format.subSamplingH) {
        case (Int32(cfYUV.rawValue), 1, 1), (Int32(cfGray.rawValue), _, _): .yuv420
        case (Int32(cfYUV.rawValue), 1, 0): .yuv422
        default: .yuv444
        }
        // swiftlint:disable:next force_unwrapping - `outputs` has every subsampling at 8 and 10 bits
        return outputs.first { $0.colorModel == .yCbCr && $0.chromaSubsampling == subsampling && ($0.bitDepth == 8) == eightBit }!
    }

    /// VapourSynth's color family of `layout`'s color model, for `queryVideoFormatID`.
    static func colorFamily(of layout: VideoPixelFormat) -> Int32 {
        switch layout.colorModel {
        case .yCbCr: Int32(cfYUV.rawValue)
        case .rgb: Int32(cfRGB.rawValue)
        }
    }

    private static func colorModel(of format: VSVideoFormat) -> VideoPixelFormat.ColorModel? {
        switch format.colorFamily {
        case Int32(cfYUV.rawValue): .yCbCr
        case Int32(cfRGB.rawValue): .rgb
        default: nil
        }
    }
}
