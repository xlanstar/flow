public import FlowModuleAPI
import Synchronization

/// Decoded frames waiting for the Render thread (docs/architecture.md#data-flow).
///
/// Single producer (`FrameSink`, or the Frame Graph's task) and single consumer (Render thread); lock- and
/// allocation-free. After a seek the consumer drops frames of old generations instead of clearing under a lock.
/// Taking frames down to `EngineConfiguration.videoFrameLowWater` wakes the Video decode thread, or down to the Frame
/// Graph's own low water its task, to refill (docs/architecture/engine.md#batched-wakeups).
@_spi(Benchmark) public final class FrameQueue: Sendable {
    @usableFromInline let ring: WakingRing<VideoFrame, NoWakeup>
    /// The Frame Graph's task waits on it (`waitForRefill`); without one nothing does.
    @usableFromInline let frameGraphWakeup = TaskWakeup()
    /// The Video decode thread writes the queue, not a Frame Graph's task: only then do taking frames and the writer wake
    /// it, as with a Frame Graph it waits on the root queue. Switched while neither producer runs.
    private let decoderWrites: Atomic<Bool>
    /// Taking frames down to it wakes the writer: the queue's low water while the Video decode thread writes, the one
    /// the Frame Graph's task last waited with while it does.
    private let refillLevel: Atomic<Int>

    /// For Benchmarks: nothing waits on the producer side unless a task calls `waitForRefill`.
    public convenience init(capacity: Int, lowWater: Int = 0) {
        self.init(capacity: capacity, lowWater: lowWater, producerWakeup: Wakeup())
    }

    /// - Parameters:
    ///   - producerWakeup: The Video decode thread's; the Render thread needs none.
    ///   - decoderWrites: Whether the Video decode thread writes it (`setDecoderWrites`).
    init(capacity: Int, lowWater: Int, producerWakeup: Wakeup, decoderWrites: Bool = true) {
        ring = WakingRing(capacity: capacity, lowWater: lowWater, producer: producerWakeup, waitsWhenFull: false, consumer: NoWakeup())
        self.decoderWrites = Atomic(decoderWrites)
        refillLevel = Atomic(lowWater)
    }

    /// Control plane, while neither the Video decode thread nor a Frame Graph's task writes: which of them writes from
    /// now on (the first node added to the Frame Graph, or the last removed).
    func setDecoderWrites(_ writes: Bool) {
        if writes { refillLevel.store(ring.lowWater, ordering: .relaxed) }
        decoderWrites.store(writes, ordering: .releasing)
    }

    var lowWater: Int { ring.lowWater }

    public var capacity: Int { ring.capacity }

    /// Frames queued; safe from any thread (snapshot), e.g. for decoder backpressure.
    @inlinable
    public var count: Int { ring.count }

    @inlinable
    public var isEmpty: Bool { ring.isEmpty }

    // MARK: Producer

    /// Returns `false` if full; the frame is not queued.
    @inlinable
    @inline(__always)
    public func push(_ frame: VideoFrame) -> Bool {
        ring.push(frame)
    }

    /// Wakes the Video decode thread, e.g. after a frame left the decoder without reaching the queue.
    func wakeProducer() {
        if decoderWrites.load(ordering: .relaxed) { ring.wakeProducer() }
    }

    /// Wakes the Video decode thread at or below the low water, where it refills; above it a wakeup changes nothing.
    func wakeProducerIfLow() {
        if decoderWrites.load(ordering: .relaxed) { ring.wakeProducerIfLow() }
    }

    /// The Frame Graph's task: at `highWater` or above, suspends until the Render thread takes the queue down to
    /// `lowWater`, so it refills once per batch; returns at once below it, or when the task is cancelled.
    public func waitForRefill(highWater: Int, lowWater: Int) async {
        refillLevel.store(lowWater, ordering: .relaxed)
        guard ring.count >= highWater else { return }
        await frameGraphWakeup.wait { ring.count <= lowWater }
    }

    // MARK: Consumer

    @inlinable
    @inline(__always)
    public func peek(_ offset: Int = 0) -> VideoFrame? {
        ring.peek(offset)
    }

    @inlinable
    @inline(__always)
    public func pop() -> VideoFrame? {
        // Not unwrapped: binding the frame adds a `CVPixelBuffer` retain and release.
        let frame = ring.ring.pop()
        if frame != nil { didTake() }
        return frame
    }

    /// Out of line: inlined into the Render thread's frame selection, it costs more than the call.
    @usableFromInline
    @inline(never)
    func didTake() {
        guard ring.count <= refillLevel.load(ordering: .relaxed) else { return }
        // `ring.didTake()` but one fence for both producers: the Video decode thread, or with a Frame Graph its task.
        atomicMemoryFence(ordering: .sequentiallyConsistent)
        if ring.refill.producer.waiting.load(ordering: .relaxed), decoderWrites.load(ordering: .relaxed) { ring.refill.producer.wakeWaiter() }
        if frameGraphWakeup.waiting.load(ordering: .relaxed) { frameGraphWakeup.wakeWaiter() }
    }

    /// Drops leading frames older than `generation`; returns how many.
    ///
    /// Newer frames stay: the producer may already see a generation the consumer has not loaded yet.
    @inlinable
    @discardableResult
    public func dropStale(current generation: Generation) -> Int {
        var dropped = 0
        while let frame = ring.peek(), Generation(frame.generation).isOlder(than: generation) {
            ring.ring.dropFirst()
            dropped += 1
        }
        // Once for the batch: the producer does not wait on a full queue.
        if dropped > 0 { didTake() }
        return dropped
    }
}
