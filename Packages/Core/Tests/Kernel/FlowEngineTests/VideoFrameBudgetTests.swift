@testable import FlowEngine
import FlowMedia
import FlowModuleAPI
import Testing

/// docs/architecture/engine.md#frame-budget: without a Frame Graph the two parts give the queue and the decoders what one
/// budget did.
struct VideoFrameBudgetTests {
    @Test(arguments: 1...12, 0...4)
    func withoutAFrameGraphMatchesOneBudget(highWater: Int, framesInFlight: Int) {
        let budget = VideoFrameBudget(highWater: highWater, displayFramesInFlight: framesInFlight)
        // High water, the longest output delay, and the landing's held frame; then on the GPU and on screen.
        let queued = highWater + VideoDecoderLimits.maxOutputDelay + 1
        var capacity = 1
        while capacity < queued { capacity *= 2 }
        #expect(budget.display.queueCapacity == capacity)
        #expect(budget.decoderHeldFrames == queued + framesInFlight + 1)
    }

    /// The defaults with `FlowMetal`'s 3 frames in flight.
    @Test func defaults() {
        let budget = VideoFrameBudget(highWater: EngineConfiguration().videoFrameHighWater, displayFramesInFlight: 3)
        #expect(budget.display.queueCapacity == 32)
        #expect(budget.decoderHeldFrames == 34)
    }
}

/// With a Frame Graph: the last segment gets the most frames its read-ahead queues, each segment before it what the
/// segments after it may hold of its frames, and the decoder the root queue on top.
struct FrameGraphBudgetTests {
    @Test(arguments: 1...12, 0...4)
    func theLastSegmentGetsTheReadAhead(highWater: Int, framesInFlight: Int) {
        let withoutFrameGraph = VideoFrameBudget(highWater: highWater, displayFramesInFlight: framesInFlight)
        let budget = VideoFrameBudget(highWater: highWater, displayFramesInFlight: framesInFlight, segmentInputFrames: [3])
        // The read-ahead, the landing's held frame; then on the GPU and on screen.
        #expect(budget.display.queuedFrames == VideoFrameBudget.maxPrereadFrames + 1)
        #expect(budget.segmentHeldFrames == [VideoFrameBudget.maxPrereadFrames + 1 + framesInFlight + 1])
        #expect(withoutFrameGraph.segmentHeldFrames.isEmpty)
        #expect(withoutFrameGraph.rootQueuedFrames == nil)
        let capacity = VideoFrameBudget.frameQueueCapacity(highWater: highWater, displayFramesInFlight: framesInFlight)
        #expect(capacity == 64, "The decoder's or the read-ahead's, whichever writes")
    }

    /// A segment may forward its input frames, so each budget adds the next segment's window, the input inside its
    /// `next()`, and that segment's budget.
    @Test func segmentsAddUpFromTheDisplay() {
        let budget = VideoFrameBudget(highWater: 5, displayFramesInFlight: 3, segmentInputFrames: [2, 0, 4])
        #expect(budget.display.heldFrames == 68)
        #expect(budget.segmentHeldFrames == [68 + 4 + 1 + 0 + 1, 68 + 4 + 1, 68])
        // Below the high water, a call's frame, and the decoder's delayed frames.
        #expect(budget.rootQueuedFrames == 5 + VideoDecoderLimits.maxOutputDelay)
        #expect(budget.rootQueueCapacity == 32)
        #expect(budget.decoderHeldFrames == 29 + 2 + 1 + 74)
    }
}

/// docs/architecture/rendering.md#frame-graph: half a second of the output, within the byte cap, between the high water
/// and the most the `FrameQueue` takes.
struct FramePrereadTests {
    static func spec(_ width: Int, _ height: Int, _ format: VideoPixelFormat, _ rate: FrameRate?) -> StreamSpec {
        StreamSpec(size: PixelSize(width: width, height: height), pixelFormat: format, color: .bt709, geometry: .identity, frameRate: rate)
    }

    @Test(arguments: [
        (spec(1920, 1080, .nv12, FrameRate(24)), 12),
        (spec(1920, 1080, .nv12, FrameRate(60)), 30),
        (spec(1920, 1080, .nv12, FrameRate(120)), 60),
        (spec(1920, 1080, .nv12, FrameRate(240)), VideoFrameBudget.maxPrereadFrames),
        (spec(1920, 1080, .nv12, nil), 15),
        // 256 MiB over 24.9 MB a frame.
        (spec(3840, 2160, .p010, FrameRate(24)), 10),
        (spec(3840, 2160, .p010, FrameRate(60)), 10),
        // 256 MiB over 199 MB: at least the high water.
        (spec(7680, 4320, .p416, FrameRate(24)), 5),
    ])
    func framesFor(_ spec: StreamSpec, _ frames: Int) {
        #expect(FramePreread(EngineConfiguration()).frames(for: spec) == frames)
    }
}
