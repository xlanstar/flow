@testable import FlowVideoToolbox
import CoreMedia
import CoreVideo
import FlowMedia
import FlowModuleAPI
import Synchronization
import Testing
import VideoToolbox

/// `FrameReorder` driven as `VTVideoDecoder` does: announce in decode order, then VideoToolbox's callback.
struct FrameReorderTests {
    final class Harness {
        let sink = RecordingSink()
        let reorder: FrameReorder
        private let image: CVPixelBuffer
        private var sequence: UInt32 = 0

        init(depth: Int, defaultDuration: MediaTime = MediaTime(value: 1, timescale: 30)) throws {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &buffer)
            image = try #require(buffer)
            reorder = FrameReorder(sink: sink, color: .bt709, geometry: .identity, defaultDuration: defaultDuration, reorderDepth: depth)
        }

        /// Announces a packet; times in 1/30 s. Returns its sequence.
        @discardableResult
        func submit(_ poc: Int32, epoch: Int = 0, pts: Int64?, dts: Int64?) -> UInt32 {
            sequence += 1
            let time = { (value: Int64?) in value.map { MediaTime(value: $0, timescale: 30) } }
            #expect(reorder.announce(sequence: sequence, order: DisplayOrder(epoch: epoch, poc: poc), fields: .progressive, pts: time(pts), dts: time(dts)))
            return sequence
        }

        func output(_ sequence: UInt32, status: OSStatus = noErr, duration: CMTime = .invalid) {
            reorder.receive(
                status: status, flags: [], image: status == noErr ? image : nil, duration: duration, generation: 3, sequence: sequence
            )
        }

        var pts: [Int64] { sink.snapshot.map { $0.pts.converted(to: 30).value } }
    }

    /// HEVC pyramid I0 P3 B2 B1 P6 B5 B4 P9 B8 B7 (reorder depth 2), each callback right after its submission, as
    /// VideoToolbox does: B2 comes back before B1 is even submitted.
    @Test func pushesInPOCOrderOnceTheDepthIsExceeded() throws {
        let harness = try Harness(depth: 2)
        for (position, poc) in [0, 3, 2, 1, 6, 5, 4, 9, 8, 7].enumerated() {
            harness.output(harness.submit(Int32(poc), pts: Int64(poc), dts: Int64(position) - 2))
        }
        #expect(harness.pts == Array(0...7), "Held until more than two frames wait")
        #expect(harness.sink.snapshot.allSatisfy { $0.generation == 3 })
        harness.reorder.finish()
        #expect(harness.pts == Array(0...9))
    }

    /// A frame waits for an earlier one still decoding; a dropped one is skipped in its turn.
    @Test func waitsForOutstandingFramesAndSkipsDropped() throws {
        let harness = try Harness(depth: 0)
        let first = harness.submit(0, pts: 0, dts: 0)
        let second = harness.submit(1, pts: 1, dts: 1)
        let third = harness.submit(2, pts: 2, dts: 2)
        harness.output(third)
        harness.output(second)
        #expect(harness.sink.snapshot.isEmpty, "Both wait for 0")
        harness.output(first, status: kVTVideoDecoderBadDataErr)
        #expect(harness.pts == [1, 2])
        #expect(harness.reorder.failure.load(ordering: .relaxed) == 0, "Bad data is recoverable")
    }

    /// A new epoch (IDR / IRAP) completes the previous one, whatever its POC.
    @Test func newEpochReleasesThePreviousOne() throws {
        let harness = try Harness(depth: 4)
        harness.output(harness.submit(0, pts: 0, dts: 0))
        harness.output(harness.submit(4, pts: 2, dts: 1))
        harness.output(harness.submit(2, pts: 1, dts: 2))
        #expect(harness.sink.snapshot.isEmpty)
        harness.output(harness.submit(0, epoch: 1, pts: 3, dts: 3))
        #expect(harness.pts == [0, 1, 2])
        harness.reorder.finish()
        #expect(harness.pts == [0, 1, 2, 3])
    }

    /// PTS = DTS in decode order (as some muxers write B-frames): PTS is out of display order, so DTS takes over before
    /// the first wrong frame is pushed.
    @Test func ptsEqualToDTSFallsBackToDTS() throws {
        let harness = try Harness(depth: 2)
        for (position, poc) in [0, 3, 2, 1, 6, 5, 4, 9, 8, 7].enumerated() {
            harness.output(harness.submit(Int32(poc), pts: Int64(position), dts: Int64(position)))
        }
        harness.reorder.finish()
        #expect(harness.pts == Array(0...9))
    }

    /// Without PTS the frame takes the DTS; without either, the previous frame's PTS plus its duration.
    @Test func missingTimestampsAreFilledIn() throws {
        let harness = try Harness(depth: 0)
        let duration = CMTime(value: 1, timescale: 30)
        harness.output(harness.submit(0, pts: 5, dts: 5), duration: duration)
        harness.output(harness.submit(1, pts: nil, dts: 6), duration: duration)
        harness.output(harness.submit(2, pts: nil, dts: nil), duration: duration)
        harness.output(harness.submit(3, pts: nil, dts: nil), duration: duration)
        #expect(harness.pts == [5, 6, 7, 8])
    }

    /// When PTS and DTS are both out of order, the previous frame's PTS plus its duration keeps PTS increasing.
    @Test func nonIncreasingTimestampsAreExtrapolated() throws {
        let harness = try Harness(depth: 0)
        for poc in 0..<4 {
            harness.output(harness.submit(Int32(poc), pts: 2, dts: nil))
        }
        #expect(harness.pts == [2, 3, 4, 5])
    }

    /// Without a timestamp from the start, frames count from zero.
    @Test func streamWithoutTimestampsStartsAtZero() throws {
        let harness = try Harness(depth: 0)
        for poc in 0..<3 {
            harness.output(harness.submit(Int32(poc), pts: nil, dts: nil))
        }
        #expect(harness.pts == [0, 1, 2])
    }

    /// `reset` (flush) forgets the timestamp history, so PTS may restart lower after a seek.
    @Test func resetForgetsTimestamps() throws {
        let harness = try Harness(depth: 0)
        harness.output(harness.submit(0, pts: 30, dts: 30))
        harness.reorder.reset()
        harness.output(harness.submit(0, epoch: 1, pts: 15, dts: 15))
        #expect(harness.pts == [30, 15])
    }

    /// A frame without a duration takes the previous frame's, in the stream's timescale; before any, the format's.
    @Test func fallsBackToPreviousDuration() throws {
        let harness = try Harness(depth: 0, defaultDuration: FrameRate(24_000, 1001).frameDuration)
        let stream = CMTime(value: 640, timescale: 15_360)
        for (frame, duration) in [CMTime.invalid, stream, .invalid].enumerated() {
            harness.output(harness.submit(Int32(frame), pts: Int64(frame), dts: Int64(frame)), duration: duration)
        }
        let durations = harness.sink.snapshot.map(\.duration)
        #expect(durations.map(\.value) == [1001, 640, 640])
        #expect(durations.map(\.timescale) == [24_000, 15_360, 15_360])
    }

    /// Each callback uncounts its frame; one that pushes nothing (held or failed) tells the sink.
    @Test func uncountsEveryCallback() throws {
        let harness = try Harness(depth: 0)
        let reorder = harness.reorder
        let sequences = [0, 2, 1].map { harness.submit(Int32($0), pts: Int64($0), dts: Int64($0)) }
        reorder.inFlight.wrappingAdd(3, ordering: .relaxed)
        harness.output(sequences[1])
        #expect(reorder.inFlight.load(ordering: .relaxed) == 2)
        #expect(harness.sink.snapshot.isEmpty && harness.sink.decreases.load(ordering: .relaxed) == 1, "Held for 0 and 1")
        harness.output(sequences[0], status: kVTVideoDecoderBadDataErr)
        #expect(reorder.inFlight.load(ordering: .relaxed) == 1)
        #expect(harness.sink.snapshot.isEmpty && harness.sink.decreases.load(ordering: .relaxed) == 2, "Failed")
        harness.output(sequences[2])
        #expect(reorder.inFlight.load(ordering: .relaxed) == 0)
        #expect(harness.pts == [1, 2])
        #expect(harness.sink.decreases.load(ordering: .relaxed) == 2, "Pushed, so the sink already knows")
    }

    @Test func refconCarriesGenerationAndSequence() {
        for (generation, sequence) in [(0, 0), (UInt32.max, FrameReorder.sequenceMask), (7, 12_345)] as [(UInt32, UInt32)] {
            let refcon = FrameReorder.refcon(generation: generation, sequence: sequence)
            #expect(refcon != nil, "Never null")
            #expect(FrameReorder.decode(refcon: refcon) == (generation, sequence))
        }
    }
}
