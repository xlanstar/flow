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

    /// The first sequence header's `frame_rate_code` with the extension's `frame_rate_extension_n` and `_d`: the rate of
    /// two-field frames, also with soft telecine; `nil` without one or for a reserved code.
    static func frameRate(_ bytes: UnsafeRawBufferPointer) -> FrameRate? {
        var rate: (numerator: Int32, denominator: Int32)?
        for offset in StartCodes(bytes) {
            if rate == nil, bytes[offset] == 0xB3, offset + 4 < bytes.count {
                let rates: [(Int32, Int32)] = [(24_000, 1001), (24, 1), (25, 1), (30_000, 1001), (30, 1), (50, 1), (60_000, 1001), (60, 1)]
                let code = Int(bytes[offset + 4] & 0x0F)
                guard (1...rates.count).contains(code) else { return nil }
                rate = rates[code - 1]
            } else if let base = rate, bytes[offset] == 0xB5, offset + 6 < bytes.count, bytes[offset + 1] >> 4 == 1 {
                let extensionN = Int32(bytes[offset + 6] >> 5 & 3), extensionD = Int32(bytes[offset + 6] & 0x1F)
                return FrameRate(base.numerator * (extensionN + 1), base.denominator * (extensionD + 1))
            } else if rate != nil, bytes[offset] == 0x00 {
                break // First picture: MPEG-1 has no extension.
            }
        }
        return rate.map { FrameRate($0.numerator, $0.denominator) }
    }

    static func frameRate(_ bytes: [UInt8]) -> FrameRate? {
        bytes.withUnsafeBytes { frameRate($0) }
    }

    /// `.progressive` when the first sequence extension sets `progressive_sequence`; `nil` otherwise, as its pictures may
    /// be fields or interlaced frames.
    static func fieldOrder(_ bytes: UnsafeRawBufferPointer) -> FieldOrder? {
        for offset in StartCodes(bytes) where offset + 2 < bytes.count && bytes[offset] == 0xB5 && bytes[offset + 1] >> 4 == 1 {
            return bytes[offset + 2] >> 3 & 1 == 1 ? .progressive : nil
        }
        return nil
    }

    static func fieldOrder(_ bytes: [UInt8]) -> FieldOrder? {
        bytes.withUnsafeBytes { fieldOrder($0) }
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
