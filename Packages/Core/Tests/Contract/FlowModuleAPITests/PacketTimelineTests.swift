import FlowMedia
import FlowModuleAPI
import Testing

private final class Owner: Sendable {}

private func packet(pts: Int64?, duration: Int64? = 1, generation: UInt32 = 0, isDiscardable: Bool = false) -> Packet {
    Packet(
        trackIndex: 0, pts: pts.map { MediaTime(value: $0, timescale: 30) }, dts: nil,
        duration: duration.map { MediaTime(value: $0, timescale: 30) }, isKeyframe: false, isDiscardable: isDiscardable,
        bytes: UnsafeRawBufferPointer(start: nil, count: 0), owner: Owner(), generation: generation
    )
}

private func time(_ value: Int64) -> MediaTime {
    MediaTime(value: value, timescale: 30)
}

/// Frames keep their packet's facts by sequence number and come out with increasing PTS and a duration.
struct PacketTimelineTests {
    @Test func stampedNumbersFindTheirPacket() throws {
        let timeline = PacketTimeline(frameRate: nil)
        let first = timeline.stamp(packet(pts: 3, duration: 2, generation: 5, isDiscardable: true))
        let second = timeline.stamp(packet(pts: 7))
        #expect(first > 0 && second != first)
        let timing = try #require(timeline.timing(first))
        #expect(timing.pts == time(3) && timing.duration == time(2))
        #expect(timing.generation == 5 && timing.isDiscardable)
        #expect(timeline.timing(second)?.pts == time(7))
        #expect(timeline.timing(0) == nil)
    }

    @Test func numbersOlderThanTheCapacityAreNotTrusted() {
        let timeline = PacketTimeline(frameRate: nil)
        let oldest = timeline.stamp(packet(pts: 0))
        for index in 1..<PacketTimeline.capacity {
            _ = timeline.stamp(packet(pts: Int64(index)))
        }
        #expect(timeline.timing(oldest)?.pts == time(0))
        _ = timeline.stamp(packet(pts: 99))
        #expect(timeline.timing(oldest) == nil)
    }

    @Test func framesTakeTheirPacketsTime() {
        let timeline = PacketTimeline(frameRate: nil)
        let first = timeline.stamp(packet(pts: 0, duration: 2, generation: 3))
        let second = timeline.stamp(packet(pts: 2, duration: 2, generation: 3))
        let frames = [timeline.frame(timeline.timing(first)), timeline.frame(timeline.timing(second))]
        #expect(frames.map(\.pts) == [time(0), time(2)])
        #expect(frames.map(\.duration) == [time(2), time(2)])
        #expect(frames.map(\.generation) == [3, 3])
    }

    /// No PTS, or one not after the previous frame: the previous frame's end.
    @Test func missingOrEarlierPTSContinuesThePreviousFrame() {
        let timeline = PacketTimeline(frameRate: nil)
        let first = timeline.stamp(packet(pts: 10, duration: 2))
        let missing = timeline.stamp(packet(pts: nil, duration: 3))
        let earlier = timeline.stamp(packet(pts: 4, duration: 1))
        #expect(timeline.frame(timeline.timing(first)).pts == time(10))
        #expect(timeline.frame(timeline.timing(missing)).pts == time(12))
        #expect(timeline.frame(timeline.timing(earlier)).pts == time(15))
    }

    @Test func decoderPTSStandsInForAMissingPacketPTS() {
        let timeline = PacketTimeline(frameRate: nil)
        let stamped = timeline.stamp(packet(pts: 4))
        let missing = timeline.stamp(packet(pts: nil))
        #expect(timeline.frame(timeline.timing(stamped), decoderPTS: time(100)).pts == time(4))
        #expect(timeline.frame(timeline.timing(missing), decoderPTS: time(9)).pts == time(9))
    }

    /// The frame rate, then the previous frame's, without a packet duration; the first frame without any time is at 0.
    @Test func missingDurationFallsBack() {
        let timeline = PacketTimeline(frameRate: FrameRate(25))
        let first = timeline.stamp(packet(pts: nil, duration: nil))
        let second = timeline.stamp(packet(pts: nil, duration: 3))
        let third = timeline.stamp(packet(pts: nil, duration: nil))
        let frame = timeline.frame(timeline.timing(first))
        #expect(frame.pts == .zero && frame.duration == FrameRate(25).frameDuration)
        #expect(timeline.frame(timeline.timing(second)).duration == time(3))
        #expect(timeline.frame(timeline.timing(third)).duration == time(3))
        let unknownRate = PacketTimeline(frameRate: nil)
        #expect(unknownRate.frame(nil).duration == time(1))
    }

    @Test func framesWithoutTimingTakeTheLatestGeneration() {
        let timeline = PacketTimeline(frameRate: nil)
        _ = timeline.stamp(packet(pts: 0, generation: 1))
        _ = timeline.stamp(packet(pts: 1, generation: 2))
        #expect(timeline.frame(nil).generation == 2)
    }

    @Test func flushLetsTheNextFrameGoBack() {
        let timeline = PacketTimeline(frameRate: nil)
        let late = timeline.stamp(packet(pts: 50))
        #expect(timeline.frame(timeline.timing(late)).pts == time(50))
        timeline.flush()
        let early = timeline.stamp(packet(pts: 5))
        #expect(timeline.frame(timeline.timing(early)).pts == time(5))
    }
}
