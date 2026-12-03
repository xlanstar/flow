import FlowModuleAPI

/// Frames the video path holds at once (docs/architecture/engine.md#幀數預算), in two parts: from the decoder to the
/// first queue, which sets the decoders' `heldFrames`, and from the last queue to the display, which sizes the
/// `FrameQueue`. Without a Frame Graph the decoder writes into the `FrameQueue`, so it is both queues; with one, the
/// decoder writes into the root queue and the segments between the two queues get `segmentHeldFrames`.
struct VideoFrameBudget: Sendable, Hashable {
    /// From the last queue to the display.
    struct Display: Sendable, Hashable {
        /// `EngineConfiguration.videoFrameHighWater`.
        var highWater: Int
        /// The display runtime's `maxFramesInFlight`.
        var framesInFlight: Int
        /// Most frames the queue's writer delays and then writes in one call.
        var writerDelay: Int

        /// Most frames queued at once: below the high water before a call, a call's frame and everything the writer
        /// delayed, and the frame the seek's landing held back.
        var queuedFrames: Int { highWater + writerDelay + 1 }

        /// `FrameQueue` slots: a power of two (`SPSCRing`) holding `queuedFrames`, so no push overflows.
        var queueCapacity: Int { VideoFrameBudget.slots(holding: queuedFrames) }

        /// Frames held from the queue on: queued, drawing on the GPU, and the one on screen.
        var heldFrames: Int { queuedFrames + framesInFlight + 1 }
    }

    var display: Display
    /// With a Frame Graph, most frames the root queue holds: below the high water before a call, a call's frame and
    /// everything the decoder delayed; the seek's landing is after the last segment. `nil` without one.
    var rootQueuedFrames: Int?
    /// Each segment's `maxHeldFrames`, first to last; empty without a Frame Graph. The last gets what the decoder would
    /// without one; another, what its downstream segment holds in its time window, the input inside its `next()`, and
    /// that segment's own budget, since a segment may forward its input frames as outputs.
    var segmentHeldFrames: [Int]
    /// From the decoder to the first queue: the frames held from that queue on, the decoders' `heldFrames`.
    var decoderHeldFrames: Int

    /// `segmentInputFrames`: each segment's `SegmentRequirements.heldInputFrames`, first to last; empty without a Frame
    /// Graph, where the first queue is the `FrameQueue`. The decoder writes the first queue and delays at most
    /// `maxOutputDelay` frames (any decoder of the media, so a fallback fits too).
    init(highWater: Int, displayFramesInFlight: Int, segmentInputFrames: [Int] = []) {
        display = Display(highWater: highWater, framesInFlight: displayFramesInFlight, writerDelay: VideoDecoderLimits.maxOutputDelay)
        var downstream = display.heldFrames
        var segmentHeldFrames = [Int](repeating: 0, count: segmentInputFrames.count)
        for index in segmentInputFrames.indices.reversed() {
            segmentHeldFrames[index] = downstream
            downstream += segmentInputFrames[index] + 1
        }
        self.segmentHeldFrames = segmentHeldFrames
        if segmentInputFrames.isEmpty {
            decoderHeldFrames = downstream
        } else {
            let rootQueued = highWater + VideoDecoderLimits.maxOutputDelay
            rootQueuedFrames = rootQueued
            decoderHeldFrames = rootQueued + downstream
        }
    }

    /// Root queue slots: a power of two (`SPSCRing`) holding `rootQueuedFrames`.
    var rootQueueCapacity: Int? { rootQueuedFrames.map(Self.slots(holding:)) }

    /// The smallest power of two at least `frames`.
    static func slots(holding frames: Int) -> Int {
        1 << (Int.bitWidth - (frames - 1).leadingZeroBitCount)
    }
}

/// A video decoder whose `outputDelay` exceeds `VideoDecoderLimits.maxOutputDelay`; its frames could overflow the
/// queue, so it fails like a decoder that cannot be made.
struct OutputDelayTooLong: Error, CustomStringConvertible {
    var delay: Int
    var description: String { "output delay of \(delay) frames exceeds \(VideoDecoderLimits.maxOutputDelay)" }
}
