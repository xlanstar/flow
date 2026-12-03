import FlowMedia
import FlowModuleAPI
import Testing

extension OutputTimeline {
    static let frames = 512
    static let host = HostTime(nanoseconds: 1_000_000)

    /// Begins a buffer at `outputTime` and pulls all of it; returns the pull's sample time.
    mutating func cycle(outputTime: Int64?) -> Int64 {
        begin(hostTime: Self.host, outputTime: outputTime, frames: Self.frames, latency: 0)
        return pull(frames: Self.frames, latencyFrames: 0).sampleTime
    }
}

/// The source's sample time follows the output's discontinuities and dropped frames; latency adds the frames into the
/// buffer.
struct OutputTimelineTests {
    @Test func continuousPullsCountFrames() {
        var timeline = OutputTimeline(sampleRate: 48_000)
        #expect(timeline.cycle(outputTime: 100) == 0)
        #expect(timeline.cycle(outputTime: 612) == 512)
        #expect(timeline.cycle(outputTime: 1124) == 1024)
    }

    @Test func forwardGapSkipsTheLostFrames() {
        var timeline = OutputTimeline(sampleRate: 48_000)
        _ = timeline.cycle(outputTime: 0)
        #expect(timeline.cycle(outputTime: 600) == 600)
    }

    /// A restart or backward jump loses an unknown number of frames: at least one, so the core re-anchors.
    @Test(arguments: [0, 511] as [Int64])
    func backwardJumpSkipsOneFrame(outputTime: Int64) {
        var timeline = OutputTimeline(sampleRate: 48_000)
        _ = timeline.cycle(outputTime: 0)
        #expect(timeline.cycle(outputTime: outputTime) == 513)
    }

    @Test func unknownOutputTimeIsContinuous() {
        var timeline = OutputTimeline(sampleRate: 48_000)
        _ = timeline.cycle(outputTime: 0)
        #expect(timeline.cycle(outputTime: nil) == 512)
        #expect(timeline.cycle(outputTime: 1024) == 1024)
    }

    @Test func skipAdvancesTheNextPull() {
        var timeline = OutputTimeline(sampleRate: 48_000)
        _ = timeline.cycle(outputTime: 0)
        timeline.skip(4096)
        #expect(timeline.cycle(outputTime: 512) == 512 + 4096)
    }

    @Test func latencyAddsTheFramesIntoTheBuffer() {
        var timeline = OutputTimeline(sampleRate: 48_000)
        let host = OutputTimeline.host
        timeline.begin(hostTime: host, outputTime: 0, frames: 512, latency: 2_000_000)
        #expect(timeline.pull(frames: 256, latencyFrames: 0) == AudioTimestamp(hostTime: host, sampleTime: 0, latency: 2_000_000))
        // 480 frames at 48 kHz = 10 ms.
        #expect(timeline.pull(frames: 256, latencyFrames: 480) == AudioTimestamp(hostTime: host, sampleTime: 256, latency: 12_000_000))
    }
}
