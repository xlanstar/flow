@testable import FlowFFmpeg
import Testing

/// MPEG-TS media time across clock jumps (docs/architecture/modules.md#ffmpeg), on synthetic 90 kHz times: video
/// frames of 3000 ticks (stream 0), audio frames of 1920 (stream 1), and subtitles (stream 2).
struct ClockTimelineTests {
    static let frame: Int64 = 3000
    static let audioFrame: Int64 = 1920

    var timeline = ClockTimeline(origin: 0, isMedia: [true, true, false])
    var position: Int64 = 0

    /// Media time of a packet at raw `time`.
    mutating func place(_ stream: Int, _ time: Int64) -> Int64 {
        position += 1000
        let duration = stream == 0 ? Self.frame : Self.audioFrame
        return time + timeline.place(stream: stream, time: time, end: time + duration, position: position)
    }

    /// Three seconds of interleaved video and audio from raw `start`; media times.
    mutating func clip(from start: Int64) -> (video: [Int64], audio: [Int64]) {
        var video: [Int64] = []
        var audio: [Int64] = []
        var audioTime = start
        for index in 0..<90 {
            let time = start + Int64(index) * Self.frame
            video.append(place(0, time))
            while audioTime < time + Self.frame {
                audio.append(place(1, audioTime))
                audioTime += Self.audioFrame
            }
        }
        return (video, audio)
    }

    /// A restarted clock continues after the latest end, and audio and video keep their relation.
    @Test mutating func jumpBackContinues() throws {
        let first = clip(from: 1000)
        let end = try #require(timeline.end)
        let next = clip(from: 1000)
        #expect(timeline.segments.count == 2)
        #expect(try #require(next.video.first) == end)
        #expect(zip(first.video, next.video).allSatisfy { $1 - $0 == end - 1000 })
        #expect(zip(first.audio, next.audio).allSatisfy { $1 - $0 == end - 1000 })
    }

    /// Audio still in the old clock after the video jumped keeps the old segment; then joins the new one.
    @Test mutating func stragglersKeepTheirSegment() throws {
        let old = try #require(clip(from: 0).audio.last) + Self.audioFrame
        let end = timeline.segments[0].end
        #expect(place(0, 0) == end)
        #expect(place(1, old) == old, "Old audio")
        #expect(place(1, 0) == end, "New audio")
        #expect(timeline.segments.count == 2)
    }

    /// A stream missing packets for seconds while another goes on has a gap, not a jump.
    @Test mutating func gapIsNotAJump() {
        _ = place(1, 0)
        for index in 0..<120 {
            _ = place(0, Int64(index) * Self.frame)
        }
        #expect(place(1, 4 * 90_000) == 4 * 90_000)
        #expect(timeline.segments.count == 1)
    }

    /// A jump forward is one even within a segment's times as the scan measured them: no other stream got there.
    @Test mutating func jumpForwardWithinTheSegment() throws {
        _ = clip(from: 0)
        let end = try #require(timeline.end)
        timeline.extend(to: 100 * 90_000)
        #expect(place(0, 50 * 90_000) == end)
        #expect(place(1, 50 * 90_000) == end)
        #expect(timeline.segments.count == 2)
    }

    /// The 33-bit clock wrapping continues exactly.
    @Test mutating func wrapContinuesExactly() {
        let start = ClockTimeline.wrap - 10 * Self.frame
        timeline = ClockTimeline(origin: start, isMedia: [true, true, false])
        var times: [Int64] = []
        for index in 0..<20 {
            times.append(place(0, (start + Int64(index) * Self.frame) % ClockTimeline.wrap))
        }
        #expect(times == (0..<20).map { Int64($0) * Self.frame })
        #expect(timeline.segments.count == 2)
    }

    /// A clock reset to a later value continues after the latest end too.
    @Test mutating func jumpForwardContinues() throws {
        _ = clip(from: 0)
        let end = try #require(timeline.end)
        #expect(place(0, 1_000_000_000) == end)
        #expect(place(1, 1_000_000_000) == end)
    }

    /// Subtitles follow the newest segment, or the one before while its time fits there.
    @Test mutating func subtitlesFollow() {
        _ = clip(from: 0)
        let end = timeline.segments[0].end
        _ = place(0, 0)
        #expect(place(2, 10) == end + 10)
        #expect(place(2, 260_000) == 260_000)
    }

    /// After a seek, streams without history start in the segment sought; `locate` maps media time to segments.
    @Test mutating func restartPlacesBySegment() {
        _ = clip(from: 0)
        _ = clip(from: 0)
        let end = timeline.segments[0].end
        #expect(timeline.locate(end - 1) == 0 && timeline.locate(end) == 1)
        timeline.restart(at: 0, time: 45_000)
        #expect(place(1, 45_000) == 45_000)
        timeline.restart(at: 1, time: 45_000)
        #expect(place(1, 45_000) == end + 45_000)
        #expect(place(0, 45_000) == end + 45_000)
    }
}
