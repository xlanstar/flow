@testable import FlowFFmpeg
import CoreVideo
import FlowMedia
import FlowModuleAPI
import Synchronization
import Testing

/// Reads each pushed frame's field codes (scripts/make-fixtures.sh), so no buffer is held.
final class FieldCodeSink: FrameSink {
    struct Frame {
        var pts: MediaTime
        var size: PixelSize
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
            pts: frame.pts, size: PixelSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer)),
            top: code(firstRow: 8), bottom: code(firstRow: 9)
        )
        frames.withLock { $0.append(recorded) }
    }

    func framesInFlightDidDecrease() {}
}

/// Interlaced clips decode to whole frames, two fields each. Neither `VideoFormat` nor `VideoFrame` carries the field
/// order, so the codes give it.
extension VideoDecoderTests {
    func decodeFields(_ fixture: Fixture) throws -> [FieldCodeSink.Frame] {
        let clip = try open(fixture)
        #expect(clip.format.frameRate == FrameRate(30_000, 1001))
        let sink = FieldCodeSink()
        let decoder = try factory.make(clip.format, accepting: Self.everyLayout, heldFrames: 8, sink: sink)
        #expect(decoder.outputFormat == .yuv420p)
        try feed(clip, to: decoder, generation: 1)
        try decoder.drain()
        let frames = sink.frames.withLock { $0 }
        #expect(frames.map { ($0.pts.seconds * 30_000 / 1001).rounded() } == (0..<frames.count).map(Double.init))
        return frames
    }

    @Test(arguments: [
        (Fixture.h264TFF1080i, PixelSize(width: 1920, height: 1080), true),
        (.h264BFF480i, PixelSize(width: 720, height: 480), false),
    ])
    func interlacedFramesHoldConsecutiveFields(_ fixture: Fixture, _ size: PixelSize, _ topFieldFirst: Bool) throws {
        let frames = try decodeFields(fixture)
        #expect(frames.count == 30)
        #expect(frames.allSatisfy { $0.size == size })
        let fields = frames.flatMap { topFieldFirst ? [$0.top, $0.bottom] : [$0.bottom, $0.top] }
        #expect(fields == (0..<60).map { $0 % 25 })
    }

    @Test func telecinedFramesRepeatFieldsThreeTwo() throws {
        let frames = try decodeFields(.h264Telecine480i)
        #expect(frames.count == 60)
        let fields = frames.flatMap { [$0.top, $0.bottom] }
        let film = (0..<48).flatMap { Array(repeating: $0 % 25, count: $0.isMultiple(of: 2) ? 2 : 3) }
        #expect(fields == film)
    }
}
