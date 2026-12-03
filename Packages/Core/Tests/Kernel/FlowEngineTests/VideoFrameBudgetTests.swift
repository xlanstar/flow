@testable import FlowEngine
import FlowModuleAPI
import Testing

/// docs/architecture/engine.md#幀數預算: without a Frame Graph the two parts give the queue and the decoders what one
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

/// With a Frame Graph: the last segment gets the decoder's budget without one, each segment before it what the segments
/// after it may hold of its frames, and the decoder the root queue on top.
struct FrameGraphBudgetTests {
    @Test(arguments: 1...12, 0...4)
    func theLastSegmentGetsTheDecodersBudget(highWater: Int, framesInFlight: Int) {
        let withoutFrameGraph = VideoFrameBudget(highWater: highWater, displayFramesInFlight: framesInFlight)
        let budget = VideoFrameBudget(highWater: highWater, displayFramesInFlight: framesInFlight, segmentInputFrames: [3])
        #expect(budget.display == withoutFrameGraph.display)
        #expect(budget.segmentHeldFrames == [withoutFrameGraph.decoderHeldFrames])
        #expect(withoutFrameGraph.segmentHeldFrames.isEmpty)
        #expect(withoutFrameGraph.rootQueuedFrames == nil)
    }

    /// A segment may forward its input frames, so each budget adds the next segment's window, the input inside its
    /// `next()`, and that segment's budget.
    @Test func segmentsAddUpFromTheDisplay() {
        let budget = VideoFrameBudget(highWater: 5, displayFramesInFlight: 3, segmentInputFrames: [2, 0, 4])
        #expect(budget.display.heldFrames == 34)
        #expect(budget.segmentHeldFrames == [34 + 4 + 1 + 0 + 1, 34 + 4 + 1, 34])
        // Below the high water, a call's frame, and the decoder's delayed frames.
        #expect(budget.rootQueuedFrames == 5 + VideoDecoderLimits.maxOutputDelay)
        #expect(budget.rootQueueCapacity == 32)
        #expect(budget.decoderHeldFrames == 29 + 2 + 1 + 40)
    }
}
