/// Chroma format of a source stream as signaled; the frame layout a decoder writes is `FlowModuleAPI`'s
/// `ChromaSubsampling` (docs/architecture/engine.md#core-protocols).
public enum ChromaFormat: Sendable, Equatable, CustomStringConvertible {
    /// 4:0:0; luma only.
    case monochrome
    /// log2 of luma samples per chroma sample: 4:2:0 (1, 1), 4:2:2 (1, 0), 4:4:4 (0, 0), 4:1:1 (2, 0), 4:4:0 (0, 1).
    case subsampled(log2Horizontal: Int, log2Vertical: Int)

    public static var yuv420: Self { .subsampled(log2Horizontal: 1, log2Vertical: 1) }
    public static var yuv422: Self { .subsampled(log2Horizontal: 1, log2Vertical: 0) }
    public static var yuv444: Self { .subsampled(log2Horizontal: 0, log2Vertical: 0) }

    /// H.264 / HEVC `chroma_format_idc`; `nil` outside 0...3.
    public init?(chromaFormatIDC idc: Int) {
        switch idc {
        case 0: self = .monochrome
        case 1: self = .yuv420
        case 2: self = .yuv422
        case 3: self = .yuv444
        default: return nil
        }
    }

    /// J:a:b notation, e.g. `4:2:0`.
    public var description: String {
        switch self {
        case .monochrome:
            return "4:0:0"
        case .subsampled(let horizontal, let vertical):
            let samples = 4 >> horizontal
            return "4:\(samples):\(vertical == 0 ? samples : 0)"
        }
    }
}
