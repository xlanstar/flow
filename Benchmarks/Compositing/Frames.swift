import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Color tags of the probe's frames (`kCVImageBuffer…` attachments).
struct ColorTags {
    var name: String
    var primaries: CFString
    var transfer: CFString
    var matrix: CFString
    /// Static HDR metadata, as `LayerFormat` encodes it.
    var hdr: Bool
    /// `kCVImageBufferChromaLocation…`; `nil` leaves it untagged.
    var chromaLocation: CFString?

    /// `name` with an optional `@center`, `@left`, or `@topleft` chroma location.
    static func named(_ name: String) throws -> ColorTags {
        let parts = name.split(separator: "@").map(String.init)
        var tags = try base(parts[0])
        tags.name = name
        if parts.count > 1 {
            tags.chromaLocation = switch parts[1] {
            case "center": kCVImageBufferChromaLocation_Center
            case "left": kCVImageBufferChromaLocation_Left
            case "topleft": kCVImageBufferChromaLocation_TopLeft
            default: throw ProbeError("unknown chroma location \(parts[1])")
            }
        }
        return tags
    }

    private static func base(_ name: String) throws -> ColorTags {
        switch name {
        case "sdr": ColorTags(name: name, primaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
                              transfer: kCVImageBufferTransferFunction_ITU_R_709_2,
                              matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2, hdr: false)
        case "p3": ColorTags(name: name, primaries: kCVImageBufferColorPrimaries_P3_D65,
                             transfer: kCVImageBufferTransferFunction_ITU_R_709_2,
                             matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2, hdr: false)
        case "2020": ColorTags(name: name, primaries: kCVImageBufferColorPrimaries_ITU_R_2020,
                               transfer: kCVImageBufferTransferFunction_ITU_R_709_2,
                               matrix: kCVImageBufferYCbCrMatrix_ITU_R_2020, hdr: false)
        case "pq": ColorTags(name: name, primaries: kCVImageBufferColorPrimaries_ITU_R_2020,
                             transfer: kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ,
                             matrix: kCVImageBufferYCbCrMatrix_ITU_R_2020, hdr: true)
        case "hlg": ColorTags(name: name, primaries: kCVImageBufferColorPrimaries_ITU_R_2020,
                              transfer: kCVImageBufferTransferFunction_ITU_R_2100_HLG,
                              matrix: kCVImageBufferYCbCrMatrix_ITU_R_2020, hdr: true)
        default: throw ProbeError("unknown color \(name); sdr, p3, 2020, pq, hlg")
        }
    }

    func attach(to buffer: CVPixelBuffer, matrix includeMatrix: Bool = true) {
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, primaries, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, transfer, .shouldPropagate)
        if includeMatrix {
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, matrix, .shouldPropagate)
            if let chromaLocation {
                CVBufferSetAttachment(buffer, kCVImageBufferChromaLocationTopFieldKey, chromaLocation, .shouldPropagate)
                CVBufferSetAttachment(buffer, kCVImageBufferChromaLocationBottomFieldKey, chromaLocation, .shouldPropagate)
            }
        }
        guard hdr, transfer == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ else { return }
        // 1000 cd/m² BT.2020 mastering display, MaxCLL 1000, MaxFALL 400 (ISO/IEC 23008-2 D.2.28, D.2.35).
        var volume = Data()
        for value: UInt16 in [8500, 39_850, 6550, 2300, 35_400, 14_600, 15_635, 16_450] {
            withUnsafeBytes(of: value.bigEndian) { volume.append(contentsOf: $0) }
        }
        for value: UInt32 in [10_000_000, 50] {
            withUnsafeBytes(of: value.bigEndian) { volume.append(contentsOf: $0) }
        }
        var light = Data()
        for value: UInt16 in [1000, 400] {
            withUnsafeBytes(of: value.bigEndian) { light.append(contentsOf: $0) }
        }
        CVBufferSetAttachment(buffer, kCVImageBufferMasteringDisplayColorVolumeKey, volume as CFData, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferContentLightLevelInfoKey, light as CFData, .shouldPropagate)
    }
}

enum FourCC {
    static func code(_ string: String) throws -> OSType {
        let bytes = Array(string.utf8)
        guard bytes.count == 4 else { throw ProbeError("pixel format must be a four-character code: \(string)") }
        return bytes.reduce(0) { $0 << 8 | OSType($1) }
    }

    static func string(_ code: OSType) -> String {
        String(decoding: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> $0) }, as: UTF8.self)
    }
}

/// Distinct test frames in one pixel format, drawn once and reused in rotation.
enum FrameSet {
    static let count = 8

    /// - Parameter pooled: Destinations from a `CVPixelBufferPool` instead of one buffer each.
    static func make(format: OSType, size: CGSize, color: ColorTags, pooled: Bool = false) throws -> [CVPixelBuffer] {
        var session: VTPixelTransferSession?
        guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session) == noErr, let session else {
            throw ProbeError("VTPixelTransferSession")
        }
        defer { VTPixelTransferSessionInvalidate(session) }
        VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix, value: color.matrix)
        VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_DestinationColorPrimaries, value: color.primaries)
        VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_DestinationTransferFunction, value: color.transfer)

        var frames: [CVPixelBuffer] = []
        var pool: CVPixelBufferPool?
        if pooled {
            let attributes: [CFString: Any] = [
                kCVPixelBufferWidthKey: Int(size.width),
                kCVPixelBufferHeightKey: Int(size.height),
                kCVPixelBufferPixelFormatTypeKey: format,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                kCVPixelBufferMetalCompatibilityKey: true,
            ]
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        }
        for index in 0..<count {
            let source = try pattern(size: size, index: index)
            // Same primaries and transfer as the destination, so the transfer only converts the matrix and layout.
            color.attach(to: source, matrix: false)
            var pooled: CVPixelBuffer?
            if let pool { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pooled) }
            let destination = try pooled ?? buffer(format: format, size: size)
            let status = VTPixelTransferSessionTransferImage(session, from: source, to: destination)
            guard status == noErr else {
                throw ProbeError("VTPixelTransferSession cannot write \(FourCC.string(format)) (\(status))")
            }
            color.attach(to: destination)
            frames.append(destination)
        }
        return frames
    }

    static func buffer(format: OSType, size: CGSize) throws -> CVPixelBuffer {
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, Int(size.width), Int(size.height), format, attributes as CFDictionary, &buffer)
        guard status == kCVReturnSuccess, let buffer else {
            throw ProbeError("CVPixelBufferCreate \(FourCC.string(format)) (\(status))")
        }
        return buffer
    }

    /// Color bars, a gray ramp, and a bar that moves with `index`, so consecutive frames differ.
    private static func pattern(size: CGSize, index: Int) throws -> CVPixelBuffer {
        let buffer = try buffer(format: kCVPixelFormatType_32BGRA, size: size)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: Int(size.width),
            height: Int(size.height),
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { throw ProbeError("CGContext") }
        let (width, height) = (size.width, size.height)
        let bars: [SIMD3<Double>] = [[1, 1, 1], [1, 1, 0], [0, 1, 1], [0, 1, 0], [1, 0, 1], [1, 0, 0], [0, 0, 1]]
        for (column, bar) in bars.enumerated() {
            context.setFillColor(red: bar.x * 0.75, green: bar.y * 0.75, blue: bar.z * 0.75, alpha: 1)
            context.fill(CGRect(x: width * CGFloat(column) / 7, y: height / 3, width: width / 7 + 1, height: height * 2 / 3))
        }
        let steps = 64
        for step in 0..<steps {
            let gray = CGFloat(step) / CGFloat(steps - 1)
            context.setFillColor(red: gray, green: gray, blue: gray, alpha: 1)
            context.fill(CGRect(x: width * CGFloat(step) / CGFloat(steps), y: 0, width: width / CGFloat(steps) + 1, height: height / 3))
        }
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: width * CGFloat(index) / CGFloat(count), y: height / 3 - 20, width: width / CGFloat(count), height: 40))
        return buffer
    }

    /// A ready sample buffer for `frame` at `pts`; `immediate` marks it to show on arrival.
    static func sampleBuffer(_ frame: CVPixelBuffer, pts: CMTime, duration: CMTime, immediate: Bool) throws -> CMSampleBuffer {
        var description: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: frame, formatDescriptionOut: &description)
        guard let description else { throw ProbeError("CMVideoFormatDescription") }
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil,
            imageBuffer: frame,
            formatDescription: description,
            sampleTiming: &timing,
            sampleBufferOut: &sample
        )
        guard let sample else { throw ProbeError("CMSampleBuffer") }
        if immediate, let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dictionary,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        return sample
    }
}

struct ProbeError: Error, CustomStringConvertible {
    var description: String

    init(_ description: String) {
        self.description = description
    }
}
