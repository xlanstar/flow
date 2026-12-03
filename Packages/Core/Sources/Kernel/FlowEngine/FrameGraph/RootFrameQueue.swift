import FlowMedia
import FlowModuleAPI
import Synchronization

/// The Frame Graph's root (docs/architecture/rendering.md#frame-graph): with a Frame Graph, `VideoFrameSink` writes the
/// decoder's frames here instead of `SeekLandingFilter`, and the first segment pulls them as its input `FrameSource`.
/// A bounded queue: the Video decode thread stops at the high water as it would at the `FrameQueue`'s, and pulling down
/// to the low water wakes it. Only frames of older generations are dropped; the landing is after the last segment.
///
/// Single producer (Video decode thread) and single consumer (the Frame Graph's task, one `next()` at a time).
final class RootFrameQueue: VideoFrameWriter, FrameSource {
    private let ring: WakingRing<VideoFrame, TaskWakeup>
    private let shared: PlaybackAtomics
    /// The decode thread pushed every frame of this generation.
    private let ended = GenerationFlag()
    /// The generation `next()` returns frames of.
    private let reading = Atomic<UInt32>(0)
    private let current: Mutex<StreamSpec>
    /// Bumped by `setSpec` before the new decoder runs, so a frame popped after it is of the new spec.
    private let specVersion = Atomic<Int>(0)
    /// `specVersion` the chain pulling was built for.
    private let readingVersion = Atomic<Int>(0)

    /// - Parameters:
    ///   - spec: The decoder's frames (`StreamSpec(video:pixelFormat:)`).
    ///   - capacity: `VideoFrameBudget.rootQueueCapacity`.
    ///   - producerWakeup: The Video decode thread's.
    init(spec: StreamSpec, capacity: Int, lowWater: Int, producerWakeup: Wakeup, shared: PlaybackAtomics) {
        ring = WakingRing(capacity: capacity, lowWater: lowWater, producer: producerWakeup, waitsWhenFull: false, consumer: TaskWakeup())
        self.shared = shared
        current = Mutex(spec)
    }

    /// Control plane, after a decoder fallback changed its output.
    func setSpec(_ spec: StreamSpec) {
        current.withLock { state in
            guard state != spec else { return }
            state = spec
            specVersion.wrappingAdd(1, ordering: .releasing)
        }
        ring.consumer.signal()
    }

    // MARK: FrameSource

    var spec: StreamSpec { current.withLock { $0 } }

    /// The next frame of the generation set by `start(_:)`; `nil` once the decoder ended it and it is all taken.
    /// - Throws: `CancellationError` if the task is cancelled, a newer generation arrived, or the spec changed (a decoder
    ///   fallback, whose frames the chain was not built for); the stage restarts.
    func next() async throws -> VideoFrame? {
        let generation = Generation(reading.load(ordering: .relaxed))
        let version = readingVersion.load(ordering: .relaxed)
        while true {
            try Task.checkCancellation()
            while let frame = ring.peek() {
                guard specVersion.load(ordering: .acquiring) == version else { throw CancellationError() }
                let arrived = Generation(frame.generation)
                if arrived == generation { return ring.pop() }
                guard arrived.isOlder(than: generation) else { throw CancellationError() }
                ring.dropFirst()
            }
            // `ended` first: setting it published every push before it.
            if ended.isSet(for: generation), ring.isEmpty { return nil }
            await ring.consumer.wait {
                !ring.isEmpty || ended.isSet(for: generation) || specVersion.load(ordering: .acquiring) != version
            }
            guard specVersion.load(ordering: .acquiring) == version else { throw CancellationError() }
        }
    }

    /// The stage's task, before pulling `generation` with a chain built for `spec`.
    func start(_ generation: Generation, spec: StreamSpec) {
        reading.store(generation.rawValue, ordering: .relaxed)
        let version = current.withLock { $0 == spec ? specVersion.load(ordering: .relaxed) : -1 }
        readingVersion.store(version, ordering: .relaxed)
    }

    // MARK: VideoFrameWriter

    var count: Int { ring.count }

    var lowWater: Int { ring.lowWater }

    /// Queues `frame`; if full, drops it and counts it in `framesOverflowed`.
    func push(_ frame: VideoFrame, seek: SeekEpoch) {
        guard ring.push(frame) else {
            shared.statistics.framesOverflowed.wrappingAdd(1, ordering: .relaxed)
            return
        }
    }

    func finish(_ generation: Generation) {
        ended.set(generation)
        ring.consumer.signal()
    }

    /// Both `VideoFrameWriter`'s and `FrameSource`'s: holds nothing, as the consumer drops frames of older generations
    /// and the stage calls `start(_:)` instead.
    func reset() {}

    func wakeProducer() {
        ring.wakeProducer()
    }

    func wakeProducerIfLow() {
        ring.wakeProducerIfLow()
    }
}
