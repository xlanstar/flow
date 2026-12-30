@testable import FlowFFmpeg
import CoreVideo
import FlowMedia
import FlowModuleAPI
import libavcodec
import libavutil
import Synchronization
import Testing

/// Reads each pushed frame's field codes (scripts/make-fixtures.sh), so no buffer is held.
final class FieldCodeSink: FrameSink {
    struct Frame {
        var pts: MediaTime
        var duration: MediaTime
        var size: PixelSize
        var fields: FrameFields
        var top: Int
        var bottom: Int
    }

    let frames = Mutex<[Frame]>([])

    func push(_ frame: VideoFrame) {
        let buffer = frame.pixelBuffer
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0).unsafelyUnwrapped
        let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        // The middle of the 64x32 code, away from its edges.
        func code(firstRow: Int) -> Int {
            var sum = 0
            var count = 0
            for y in stride(from: firstRow, to: 24, by: 2) {
                for x in 16..<48 {
                    sum += Int(luma.load(fromByteOffset: y * bytesPerRow + x, as: UInt8.self))
                    count += 1
                }
            }
            let mean = Double(sum) / Double(count)
            return Int(((mean - 16) / 8).rounded())
        }
        let recorded = Frame(
            pts: frame.pts, duration: frame.duration,
            size: PixelSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer)), fields: frame.fields,
            top: code(firstRow: 8), bottom: code(firstRow: 9)
        )
        frames.withLock { $0.append(recorded) }
    }

    func framesInFlightDidDecrease() {}
}

/// Interlaced clips decode to whole frames, two fields each, flagged with their field order; soft telecine to
/// progressive frames that repeat a field (docs/architecture/engine.md#core-protocols).
extension VideoDecoderTests {
    func decodeFields(_ fixture: Fixture) throws -> (VideoFormat, [FieldCodeSink.Frame]) {
        let clip = try open(fixture)
        let sink = FieldCodeSink()
        let decoder = try factory.make(clip.format, accepting: Self.everyLayout, heldFrames: 8, sink: sink)
        #expect(decoder.outputFormat == .yuv420p)
        try feed(clip, to: decoder, generation: 1)
        try decoder.drain()
        return (clip.format, sink.frames.withLock { $0 })
    }

    @Test(arguments: [
        (Fixture.h264TFF1080i, PixelSize(width: 1920, height: 1080), FieldOrder.topFieldFirst, 30),
        (.h264BFF480i, PixelSize(width: 720, height: 480), .bottomFieldFirst, 30),
        (.h264TFF1080iTS, PixelSize(width: 1920, height: 1080), .topFieldFirst, 12),
        (.mpeg2TFF480i, PixelSize(width: 720, height: 480), .topFieldFirst, 15),
    ])
    func interlacedFramesHoldConsecutiveFields(_ fixture: Fixture, _ size: PixelSize, _ order: FieldOrder, _ count: Int) throws {
        let (format, frames) = try decodeFields(fixture)
        #expect(format.fieldOrder == nil, "Neither the container nor the sequence header declares an order")
        #expect(format.frameRate == FrameRate(30_000, 1001) && format.timeGrid == nil)
        #expect(frames.count == count)
        #expect(frames.allSatisfy { $0.size == size })
        #expect(frames.allSatisfy { $0.fields == FrameFields(order: order) })
        #expect(frames.map { ($0.pts.seconds * 30_000 / 1001).rounded() } == (0..<count).map(Double.init))
        let fields = frames.flatMap { order == .topFieldFirst ? [$0.top, $0.bottom] : [$0.bottom, $0.top] }
        #expect(fields == (0..<(2 * count)).map { $0 % 25 })
    }

    /// Hard telecine: every frame is coded interlaced, some mixing two film frames.
    @Test func telecinedFramesRepeatFieldsThreeTwo() throws {
        let (format, frames) = try decodeFields(.h264Telecine480i)
        #expect(format.frameRate == FrameRate(30_000, 1001) && format.timeGrid == nil)
        #expect(frames.count == 60)
        #expect(frames.allSatisfy { $0.fields == FrameFields(order: .topFieldFirst) })
        #expect(frames.map { ($0.pts.seconds * 30_000 / 1001).rounded() } == (0..<60).map(Double.init))
        let fields = frames.flatMap { [$0.top, $0.bottom] }
        let film = (0..<48).flatMap { Array(repeating: $0 % 25, count: $0.isMultiple(of: 2) ? 2 : 3) }
        #expect(fields == film)
    }

    /// Soft telecine: one progressive frame per film frame, every other one shown for three fields. Frames keep the
    /// container's 3:2 times on the field grid, `timeGrid`; the frame rate is the film's. MP4 has the time to the next
    /// frame in decode order, so with B-frames only the repeated fields tell how long a frame is shown.
    @Test(arguments: [Fixture.h264SoftTelecine480iTS, .h264SoftTelecine480i, .h264SoftTelecine480iBFrames])
    func softTelecinedFramesRepeatAField(_ fixture: Fixture) throws {
        let (format, frames) = try decodeFields(fixture)
        #expect(format.fieldOrder == .progressive)
        #expect(format.frameRate == FrameRate(24_000, 1001))
        #expect(format.timeGrid == FrameRate(60_000, 1001))
        #expect(frames.count == 24)
        #expect(frames.map(\.fields.order) == Array(repeating: .progressive, count: 24))
        let repeated = (0..<24).map { UInt8($0.isMultiple(of: 2) ? 1 : 0) }
        #expect(frames.map(\.fields.repeatedFields) == repeated)
        let field = 1001.0 / 60_000
        let starts = repeated.reduce(into: [0.0]) { $0.append($0.last.unsafelyUnwrapped + Double(2 + $1) * field) }
        #expect(zip(frames, starts).allSatisfy { abs($0.pts.seconds - $1) < 0.001 })
        let durationsFollowFields = zip(frames, repeated).allSatisfy { abs($0.duration.seconds - Double(2 + $1) * field) < 0.001 }
        #expect(durationsFollowFields == (fixture != .h264SoftTelecine480iBFrames))
        #expect(frames.map(\.top) == (0..<24).map { $0 % 25 })
        #expect(frames.allSatisfy { $0.top == $0.bottom })
    }

    /// A stream declared progressive keeps its frames progressive.
    @Test func fieldsFollowTheFrameFlags() {
        var frame = AVFrame()
        #expect(FFmpegVideoDecoder.fields(of: frame, isProgressive: false) == .progressive)
        frame.repeat_pict = 1
        #expect(FFmpegVideoDecoder.fields(of: frame, isProgressive: false) == FrameFields(order: .progressive, repeatedFields: 1))
        frame.repeat_pict = 0
        frame.flags = AV_FRAME_FLAG_INTERLACED
        #expect(FFmpegVideoDecoder.fields(of: frame, isProgressive: false) == FrameFields(order: .bottomFieldFirst))
        frame.flags |= AV_FRAME_FLAG_TOP_FIELD_FIRST
        #expect(FFmpegVideoDecoder.fields(of: frame, isProgressive: false) == FrameFields(order: .topFieldFirst))
        #expect(FFmpegVideoDecoder.fields(of: frame, isProgressive: true) == .progressive)
    }
}

/// 3:2 soft telecine from the first frames' durations.
struct SoftTelecineTests {
    static let fieldRate = FrameRate(60_000, 1001)

    /// `fields` per frame on the 59.94 Hz field grid, as MPEG-TS's 90 kHz rounds them.
    static func durations(_ fields: [Int]) -> [MediaTime] {
        fields.map { MediaTime(value: (Int64($0) * 90_000 * 1001 + 30_000) / 60_000, timescale: 90_000) }
    }

    @Test func threeTwoIsSoftTelecine() {
        #expect(SoftTelecine.isThreeTwo(Self.durations([3, 2, 3, 2, 3, 2, 3, 2]), fieldRate: Self.fieldRate))
        #expect(SoftTelecine.isThreeTwo(Self.durations([3, 3, 2, 2, 3, 2, 2, 3]), fieldRate: Self.fieldRate), "Decode order")
    }

    @Test func otherCadencesAreNot() {
        #expect(!SoftTelecine.isThreeTwo(Self.durations(Array(repeating: 2, count: 8)), fieldRate: Self.fieldRate), "Interlaced")
        #expect(!SoftTelecine.isThreeTwo(Self.durations([3, 2, 3, 2, 3, 2, 3]), fieldRate: Self.fieldRate), "Too few")
        #expect(!SoftTelecine.isThreeTwo(Self.durations([3, 3, 3, 2, 3, 3, 3, 2]), fieldRate: Self.fieldRate))
        #expect(!SoftTelecine.isThreeTwo(Self.durations([3, 2, 3, 2, 4, 2, 3, 2]), fieldRate: Self.fieldRate))
    }

    /// The film's rate is 2/5 of the field rate; the grid is the field rate.
    @Test func appliedGivesTheFilmRateAndTheFieldGrid() {
        let format = VideoFormat(
            codec: .mpeg2Video, chromaFormat: .yuv420, chromaBitDepth: 8, size: PixelSize(width: 720, height: 480),
            frameRate: FrameRate(30_000, 1001)
        )
        #expect(SoftTelecine.fieldRate(of: format) == Self.fieldRate)
        let applied = SoftTelecine.applied(to: format, fieldRate: Self.fieldRate)
        #expect(applied.frameRate == FrameRate(24_000, 1001) && applied.timeGrid == Self.fieldRate)
        var progressive = format
        progressive.fieldOrder = .progressive
        #expect(SoftTelecine.fieldRate(of: progressive) == nil, "progressive_sequence repeats no field")
    }
}

/// Containers' field orders, and what the sequence header says when they have none.
struct FieldOrderMappingTests {
    @Test func swappedOrdersAreUnknown() {
        #expect(TrackMapping.fieldOrder(AV_FIELD_PROGRESSIVE) == .progressive)
        #expect(TrackMapping.fieldOrder(AV_FIELD_TT) == .topFieldFirst)
        #expect(TrackMapping.fieldOrder(AV_FIELD_BB) == .bottomFieldFirst)
        #expect(TrackMapping.fieldOrder(AV_FIELD_TB) == nil, "FFmpeg writes TB for top field first")
        #expect(TrackMapping.fieldOrder(AV_FIELD_BT) == nil)
        #expect(TrackMapping.fieldOrder(AV_FIELD_UNKNOWN) == nil)
    }

    /// MPEG-2: `frame_rate_code` scaled by the extension's `frame_rate_extension_n` / `_d`, and `progressive_sequence`.
    @Test func mpeg2SequenceHeader() {
        // 720x480, frame_rate_code 4 (30000/1001); sequence extension Main@Main, then progressive_sequence and 4:2:0.
        func header(progressive: Bool, extensionN: UInt8 = 0, extensionD: UInt8 = 0) -> [UInt8] {
            [
                0, 0, 1, 0xB3, 0x2D, 0x01, 0xE0, 0x24, 0, 0, 0, 0,
                0, 0, 1, 0xB5, 0x14, progressive ? 0x8A : 0x82, 0, 0, 0, extensionN << 5 | extensionD,
                0, 0, 1, 0x00,
            ]
        }
        #expect(MPEG2Header.frameRate(header(progressive: false)) == FrameRate(30_000, 1001))
        #expect(MPEG2Header.frameRate(header(progressive: false, extensionN: 1, extensionD: 0)) == FrameRate(60_000, 1001))
        #expect(MPEG2Header.frameRate(header(progressive: false, extensionN: 0, extensionD: 1)) == FrameRate(15_000, 1001))
        #expect(MPEG2Header.fieldOrder(header(progressive: true)) == .progressive)
        #expect(MPEG2Header.fieldOrder(header(progressive: false)) == nil)
        // MPEG-1: no extension before the first picture.
        #expect(MPEG2Header.frameRate([0, 0, 1, 0xB3, 0x16, 0x00, 0xF0, 0x23, 0, 0, 0, 0, 0, 0, 1, 0x00]) == FrameRate(25))
    }
}
