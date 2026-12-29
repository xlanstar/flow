@testable import PlaybackWorkload
import Testing

/// `cadenceBreaks` (docs/benchmark.md#pause-first-frame-and-pacing): frames off the cadence the content has on the display.
struct CadenceBreaksTests {
    /// 23.976p on 60 Hz: 2.5 refreshes per frame, 3 and 2 in turn.
    static let film = (frame: UInt64(41_708_333), refresh: UInt64(16_666_666))
    /// 24p on 120 Hz: 5 refreshes per frame.
    static let film120 = (frame: UInt64(41_666_666), refresh: UInt64(8_333_333))

    /// Intervals of one frame each, shown for `refreshes`.
    static func intervals(_ refreshes: [Int64], frame: UInt64, refresh: UInt64) -> [DisplayInterval] {
        refreshes.map { DisplayInterval(content: frame, shown: $0 * Int64(refresh)) }
    }

    /// Every pair of 3:2 sums to 5, and 5:5 is whole; 3, 3 repeats a refresh, and 6 at 5 per frame repeats one.
    @Test(arguments: [
        ([Int64(3), 2, 3, 2], film, 0),
        ([3, 3], film, 1),
        ([2, 3, 2, 3, 3, 2], film, 1),
        ([5, 5, 6, 5], film120, 1),
        ([5, 5, 5], film120, 0),
    ])
    func refreshesPerFrame(_ refreshes: [Int64], display: (frame: UInt64, refresh: UInt64), breaks: Int) {
        #expect(cadenceBreaks(Self.intervals(refreshes, frame: display.frame, refresh: display.refresh), refreshNanoseconds: display.refresh) == breaks)
    }

    /// A frame skipped (dropped) shows as an interval of two frames' content: one break, whatever it was shown for.
    @Test func aSkippedFrameBreaksOnce() {
        let (frame, refresh) = Self.film120
        var intervals = Self.intervals([5, 5, 5, 5], frame: frame, refresh: refresh)
        intervals[2] = DisplayInterval(content: 2 * frame, shown: 5 * Int64(refresh))
        #expect(cadenceBreaks(intervals, refreshNanoseconds: refresh) == 1)
    }

    /// A late virtual vsync that skips a refresh at a frame boundary shows one frame a refresh longer and the next a
    /// refresh shorter: both count, so the scenarios gate with a budget rather than at 0.
    @Test func aSkippedRefreshCountsBothFrames() {
        let (frame, refresh) = Self.film
        #expect(cadenceBreaks(Self.intervals([3, 2, 4, 1, 3, 2], frame: frame, refresh: refresh), refreshNanoseconds: refresh) == 2)
    }

    /// A subtitle cue redraws the frame on screen a refresh after it appeared: the frame counts from its first
    /// presentation, so the cadence holds.
    @Test func aRedrawOfTheSameFrameIsNoBreak() {
        let (frame, refresh) = Self.film
        var presentations: [PresentationRecorder.Sample] = []
        var time: UInt64 = 1_000_000_000
        for (index, refreshes) in [UInt64(3), 2, 3, 2, 3, 2].enumerated() {
            let pts = Int64(UInt64(index) * frame)
            presentations.append(Self.sample(at: time, pts: pts))
            if index == 2 { presentations.append(Self.sample(at: time + refresh, pts: pts)) }
            time += refreshes * refresh
        }
        let intervals = displayIntervals(presentations) { $0.expectedNanoseconds }
        #expect(intervals.count == 5)
        #expect(cadenceBreaks(intervals, refreshNanoseconds: refresh) == 0)
    }

    static func sample(at time: UInt64, pts: Int64) -> PresentationRecorder.Sample {
        PresentationRecorder.Sample(presentedNanoseconds: time, expectedNanoseconds: time, ptsNanoseconds: pts, generation: 1, gpuNanoseconds: 0)
    }
}
