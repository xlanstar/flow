import FlowMedia

/// Facts from an MPEG-1/2 video sequence header and extension (ISO/IEC 13818-2 §6.2.2), in `extradata` or a keyframe.
enum MPEG2Header {
    /// `chroma_format` of the first sequence extension; `nil` without one (MPEG-1).
    static func chromaFormat(_ bytes: UnsafeRawBufferPointer) -> ChromaFormat? {
        // extension_start_code 0xB5, then extension_start_code_identifier 1 (sequence extension).
        for offset in StartCodes(bytes) where offset + 2 < bytes.count && bytes[offset] == 0xB5 && bytes[offset + 1] >> 4 == 1 {
            return switch bytes[offset + 2] >> 1 & 3 {
            case 1: .yuv420
            case 2: .yuv422
            case 3: .yuv444
            default: nil
            }
        }
        return nil
    }

    static func chromaFormat(_ bytes: [UInt8]) -> ChromaFormat? {
        bytes.withUnsafeBytes { chromaFormat($0) }
    }

    /// The picture size of the first sequence header, with the extension's high bits; `nil` without one.
    static func size(_ bytes: UnsafeRawBufferPointer) -> PixelSize? {
        var size: PixelSize?
        for offset in StartCodes(bytes) {
            // sequence_header_code 0xB3: horizontal_size_value and vertical_size_value, 12 bits each.
            if size == nil, bytes[offset] == 0xB3, offset + 3 < bytes.count {
                let width = Int(bytes[offset + 1]) << 4 | Int(bytes[offset + 2]) >> 4
                let height = Int(bytes[offset + 2] & 0x0F) << 8 | Int(bytes[offset + 3])
                size = PixelSize(width: width, height: height)
            } else if let base = size, bytes[offset] == 0xB5, offset + 3 < bytes.count, bytes[offset + 1] >> 4 == 1 {
                // Sequence extension: horizontal_size_extension and vertical_size_extension, 2 bits each.
                let horizontal = Int(bytes[offset + 2] & 1) << 1 | Int(bytes[offset + 3] >> 7)
                let vertical = Int(bytes[offset + 3] >> 5) & 3
                return PixelSize(width: base.width | horizontal << 12, height: base.height | vertical << 12)
            } else if size != nil, bytes[offset] == 0x00 {
                break // First picture: MPEG-1 has no extension.
            }
        }
        return size.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// `color` with what it leaves unspecified from the first sequence display extension's colour description.
    static func color(_ bytes: UnsafeRawBufferPointer, filling color: ColorInfo) -> ColorInfo {
        // extension_start_code_identifier 2, video_format (3 bits), colour_description (1 bit), then one byte each.
        for offset in StartCodes(bytes) where offset + 4 < bytes.count && bytes[offset] == 0xB5 && bytes[offset + 1] >> 4 == 2 {
            guard bytes[offset + 1] & 1 == 1 else { break }
            var color = color
            if color.primaries == .unspecified { color.primaries = ColorPrimaries(h273: Int(bytes[offset + 2])) }
            if color.transfer == .unspecified { color.transfer = TransferCharacteristics(h273: Int(bytes[offset + 3])) }
            if color.matrix == .unspecified { color.matrix = MatrixCoefficients(h273: Int(bytes[offset + 4])) }
            return color
        }
        return color
    }

    static func color(_ bytes: [UInt8], filling color: ColorInfo) -> ColorInfo {
        bytes.withUnsafeBytes { Self.color($0, filling: color) }
    }
}
