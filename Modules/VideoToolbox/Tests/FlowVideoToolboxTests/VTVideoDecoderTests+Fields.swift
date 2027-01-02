@testable import FlowVideoToolbox
import CoreVideo
import FlowMedia
import FlowModuleAPI
import Testing

/// Each frame's fields: from FFmpeg's H.264 parser, or the ProRes frame header (docs/architecture/engine.md#core-protocols).
extension VTVideoDecoderTests {
    /// The parser reads MBAFF frames' field order from their field POCs and `pic_struct`.
    @Test(arguments: [("h264-1080i-tff.mp4", FieldOrder.topFieldFirst), ("h264-480i-bff.mp4", .bottomFieldFirst)])
    func parserGivesTheFieldOrder(_ fixture: String, _ order: FieldOrder) async throws {
        let clip = try await open(fixture)
        #expect(clip.format.fieldOrder == nil)
        let parser = try PictureParser(clip.format)
        var fields: [FrameFields] = []
        while let packet = try clip.demuxer.readPacket() {
            fields.append(parser.picture(of: packet.bytes).fields)
        }
        #expect(fields == Array(repeating: FrameFields(order: order), count: 30))
    }

    /// A frame whose field POCs are equal is progressive in a stream that may interlace, also after an interlaced one:
    /// FFmpeg's parser leaves its field order as it was.
    @Test func parserGivesEachFrameItsOwnFieldOrder() throws {
        // Main profile, `frame_mbs_only_flag` and `mb_adaptive_frame_field_flag` 0, 4-bit frame_num and POC.
        let sps = [0x67, 77, 0, 30] + Self.bits("1 1 1 1 010 0 000010100 0001000 0 0 1 0 0")
        // `bottom_field_pic_order_in_frame_present_flag` 1.
        let pps = [0x68] + Self.bits("1 1 0 1 1 1 1 0 00 1 1 1 0 0 0")
        let record = [1, 77, 0, 30, 0xFF, 0xE1, 0, UInt8(sps.count)] + sps + [1, 0, UInt8(pps.count)] + pps
        var format = VideoFormat(codec: .h264, chromaFormat: .yuv420, chromaBitDepth: 8, size: PixelSize(width: 320, height: 256))
        format.extradata = record
        let parser = try PictureParser(format)
        // IDR slices that differ in `delta_pic_order_cnt_bottom`: 1, then 0.
        let orders = ["010", "1"].map { delta in
            let slice = [0x65] + Self.bits("1 0001000 1 0000 0 1 0000 \(delta) 0 0 1111111111111111")
            return ([0, 0, 0, UInt8(slice.count)] + slice).withUnsafeBytes { parser.picture(of: $0).fields.order }
        }
        #expect(orders == [.topFieldFirst, .progressive])
    }

    /// Bytes of `text`'s binary digits, then the RBSP stop bit.
    private static func bits(_ text: String) -> [UInt8] {
        var digits = text.filter { $0 != " " } + "1"
        digits += String(repeating: "0", count: (8 - digits.count % 8) % 8)
        return stride(from: 0, to: digits.count, by: 8).compactMap { UInt8(digits.dropFirst($0).prefix(8), radix: 2) }
    }

    /// The hardware decoder takes no interlaced H.264 (M4 Max: `VTDecompressionSessionCreate` fails with -12911), so
    /// `make` throws and the engine falls back to software (docs/codecs.md#video); where it does, frames carry the order.
    @Test(arguments: [("h264-1080i-tff.mp4", FieldOrder.topFieldFirst), ("h264-480i-bff.mp4", .bottomFieldFirst)])
    func interlacedH264DecodesOnlyWithAHardwareSession(_ fixture: String, _ order: FieldOrder) async throws {
        let clip = try await open(fixture)
        #expect(factory.support(for: clip.format) == .hardware, "Only making the session tells")
        guard await videoToolboxMakesSession(for: fixture) else {
            #expect(throws: VTError.self) { try factory.make(clip.format, sink: RecordingSink()) }
            return
        }
        let sink = RecordingSink()
        let decoder = try factory.make(clip.format, sink: sink)
        try feed(clip, to: decoder, generation: 1)
        try decoder.drain()
        let frames = sink.snapshot
        #expect(frames.count == 30)
        #expect(frames.allSatisfy { $0.fields == FrameFields(order: order) })
    }

    /// Soft telecine decodes in hardware: progressive frames, every other one repeating a field, at the container's
    /// 3:2 times.
    @Test(arguments: ["h264-480i-soft-telecine.mp4", "h264-480i-soft-telecine-bframes.mp4"])
    func softTelecinedFramesRepeatAField(_ fixture: String) async throws {
        let clip = try await open(fixture)
        #expect(clip.format.fieldOrder == .progressive)
        #expect(factory.support(for: clip.format) == .hardware)
        let sink = RecordingSink()
        let decoder = try factory.make(clip.format, sink: sink)
        try feed(clip, to: decoder, generation: 1)
        try decoder.drain()
        let frames = sink.snapshot
        #expect(frames.count == 24)
        let repeated = (0..<24).map { UInt8($0.isMultiple(of: 2) ? 1 : 0) }
        #expect(frames.map(\.fields) == repeated.map { FrameFields(order: .progressive, repeatedFields: $0) })
        let field = 1001.0 / 60_000
        let starts = repeated.reduce(into: [0.0]) { $0.append($0.last.unsafelyUnwrapped + Double(2 + $1) * field) }
        #expect(zip(frames, starts).allSatisfy { abs($0.pts.seconds - $1) < 0.001 })
        #expect(try frames.map { try Self.fieldCodes($0).top } == (0..<24).map { $0 % 25 })
    }

    /// ProRes: `interlace_mode` in each frame header; VideoToolbox outputs whole frames.
    @Test(.requiresVideoToolboxDecoder(for: "prores-480i-bff.mov"))
    func proResFramesCarryTheirFieldOrder() async throws {
        let clip = try await open("prores-480i-bff.mov")
        let sink = RecordingSink()
        let decoder = try factory.make(clip.format, sink: sink)
        try feed(clip, to: decoder, generation: 1)
        try decoder.drain()
        let frames = sink.snapshot
        #expect(frames.count == 3)
        #expect(frames.allSatisfy { $0.fields == FrameFields(order: .bottomFieldFirst) })
        #expect(frames.allSatisfy { CVPixelBufferGetWidth($0.pixelBuffer) == 720 && CVPixelBufferGetHeight($0.pixelBuffer) == 480 })
        let fields = try frames.flatMap { frame in
            let codes = try Self.fieldCodes(frame)
            return [codes.bottom, codes.top]
        }
        #expect(fields == Array(0..<6))
    }

    /// The field codes of scripts/make-fixtures.sh: the mean luma of the code's rows of each field, in 8 or 16 bits.
    private static func fieldCodes(_ frame: VideoFrame) throws -> (top: Int, bottom: Int) {
        let buffer = frame.pixelBuffer
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let luma = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0))
        let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let isWide = CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_422YpCbCr16BiPlanarVideoRange
        func code(firstRow: Int) -> Int {
            var sum = 0.0
            var count = 0
            for y in stride(from: firstRow, to: 24, by: 2) {
                for x in 16..<48 {
                    sum += isWide
                        ? Double(luma.load(fromByteOffset: y * bytesPerRow + 2 * x, as: UInt16.self)) / 256
                        : Double(luma.load(fromByteOffset: y * bytesPerRow + x, as: UInt8.self))
                    count += 1
                }
            }
            return Int(((sum / Double(count) - 16) / 8).rounded())
        }
        return (code(firstRow: 8), code(firstRow: 9))
    }
}
