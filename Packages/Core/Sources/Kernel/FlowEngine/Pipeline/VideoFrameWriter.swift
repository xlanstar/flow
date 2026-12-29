public import FlowModuleAPI

/// Where `VideoFrameSink` writes the frames of the current generation: `FrameQueueWriter`, a stage in front of it
/// (`SeekLandingFilter`), or the Frame Graph's `RootFrameQueue`. A generic parameter, never `any`
/// (docs/benchmark.md#abstraction-tax). One producer at a time: the Video decode thread or the decoder's callback, or for the
/// writers after a Frame Graph its pull task.
@_spi(Benchmark) public protocol VideoFrameWriter: AnyObject, Sendable {
    /// Frames waiting in the queue; the Video decode thread's high water counts them.
    var count: Int { get }
    /// At or below this the Video decode thread refills (docs/architecture/engine.md#batched-wakeups).
    var lowWater: Int { get }
    /// Writes `frame` of `seek`'s generation, the current one.
    func push(_ frame: VideoFrame, seek: SeekEpoch)
    /// Every frame of `generation` was pushed.
    func finish(_ generation: Generation)
    /// Decode thread, on a generation change: drops frames held for the previous one.
    func reset()
    /// Wakes the Video decode thread, e.g. after a frame left the decoder without reaching the queue.
    func wakeProducer()
    /// Wakes the Video decode thread at or below the low water, where it refills.
    func wakeProducerIfLow()
}
