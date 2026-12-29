import FlowMedia
public import FlowModuleAPI
import Synchronization

/// The last stage before the Render thread: queues frames into the `FrameQueue` and publishes each generation's first
/// frame and end, which start playback and end video (docs/architecture/engine.md#clock-and-av-sync). Written by the
/// decoder's side, or with a Frame Graph by its pull task.
@_spi(Benchmark) public final class FrameQueueWriter: VideoFrameWriter {
    public let queue: FrameQueue
    private let shared: PlaybackAtomics
    private let sync: SyncController

    public init(queue: FrameQueue, shared: PlaybackAtomics, sync: SyncController) {
        self.queue = queue
        self.shared = shared
        self.sync = sync
    }

    public var count: Int { queue.count }

    public var lowWater: Int { queue.lowWater }

    /// Queues `frame`; if full, drops it and counts it in `framesOverflowed`.
    public func push(_ frame: VideoFrame, seek: SeekEpoch) {
        let generation = seek.generation
        if !shared.videoReady.isSet(for: generation) {
            // Only this side adds, so room now means the push below succeeds; a stale count only overstates the level.
            guard queue.count < queue.capacity else {
                overflowed()
                return
            }
            // Hold first: `videoReady` (a release store) lets the monitor report the restart without a draw (no display, or
            // after `displayWaitLimit`), and the push's release (docs/architecture/engine.md#spsc-ring-buffer) lets the
            // Render thread draw the frame; either way the monitor then reads the clock as the position.
            sync.videoQueued(generation, firstPTS: frame.pts.nanoseconds)
            shared.videoFirstPTS.store(frame.pts.nanoseconds, ordering: .relaxed)
            shared.videoReady.set(generation)
        }
        guard queue.push(frame) else {
            overflowed()
            return
        }
    }

    private func overflowed() {
        shared.statistics.framesOverflowed.wrappingAdd(1, ordering: .relaxed)
    }

    public func finish(_ generation: Generation) {
        shared.videoEnded.set(generation)
    }

    /// Holds nothing: the Render thread drops frames of older generations.
    public func reset() {}

    public func wakeProducer() {
        queue.wakeProducer()
    }

    public func wakeProducerIfLow() {
        queue.wakeProducerIfLow()
    }
}
