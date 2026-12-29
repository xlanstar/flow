public import FlowModuleAPI

/// The PCM ring between the Audio decode thread (producer) and the Audio render thread (consumer).
///
/// Samples go to a `SampleRing`; a side ring of marks records the media time and generation where a run of samples
/// starts, so the consumer maps any read position to media time and skips stale generations without locks.
/// Taking samples down to `lowWaterFrames`, or freeing marks it waits for, wakes the Audio decode thread
/// (docs/architecture/engine.md#batched-wakeups).
// @unchecked: producer fields belong to the Audio decode thread, consumer fields to the Audio render thread.
@_spi(Benchmark) public final class PCMBuffer: @unchecked Sendable {
    struct Mark {
        /// Frame position where this run starts.
        var position: Int64
        /// Media time of that frame, nanoseconds.
        var media: Int64
        var generation: Generation
        /// End of stream for `generation`; no samples follow until the next mark.
        var isEnd: Bool
    }

    /// Contiguous run at the read position.
    public struct Segment {
        var generation: Generation
        /// Media time of the first frame, nanoseconds.
        var media: Int64
        /// Frames readable now without crossing a mark.
        var frames: Int
        var isEnd: Bool
    }

    let format: PCMFormat
    private let samples: SampleRing
    /// In frames; `EngineConfiguration.audioLowWater` is its low water.
    private let refill: RefillWakeup
    /// Low water 0: the producer waits for marks only when they are full.
    private let marks: WakingRing<Mark, NoWakeup>
    private let channels: Int

    // Producer state.
    private var writtenFrames: Int64 = 0
    private var producerGeneration: Generation = 0
    private var expectedMedia: Int64?

    // Consumer state.
    private var readFrames: Int64 = 0
    private var mark: Mark?

    /// For Benchmarks: nothing waits on the producer side.
    public convenience init(format: PCMFormat, capacityFrames: Int, lowWaterFrames: Int) {
        self.init(format: format, capacityFrames: capacityFrames, lowWaterFrames: lowWaterFrames, producerWakeup: Wakeup())
    }

    /// - Parameter capacityFrames: Rounded up to a power of two in samples.
    /// - Parameter producerWakeup: The Audio decode thread's; the Audio render thread needs none.
    init(format: PCMFormat, capacityFrames: Int, lowWaterFrames: Int, producerWakeup: Wakeup) {
        self.format = format
        channels = format.channelCount
        samples = SampleRing(capacity: capacityFrames * format.channelCount)
        refill = RefillWakeup(
            producer: producerWakeup, lowWater: lowWaterFrames, capacity: samples.capacity / channels, waitsWhenFull: false
        )
        marks = WakingRing(capacity: 256, lowWater: 0, producer: producerWakeup, waitsWhenFull: true, consumer: NoWakeup())
    }

    /// At or below it, taking samples wakes the producer.
    var lowWaterFrames: Int { refill.lowWater }

    /// Frames queued; any thread (snapshot).
    var bufferedFrames: Int { samples.count / channels }

    /// Whether another run can start; any thread (snapshot).
    var hasMarkSpace: Bool { marks.count < marks.capacity }

    /// Timestamp deviation tolerated without starting a new run; containers round timestamps (MKV to 1 ms).
    static let gapTolerance: Int64 = 2_000_000

    // MARK: Producer (Audio decode thread)

    /// Appends whole frames; returns frames written (fewer if full).
    @discardableResult
    public func write(_ buffer: UnsafeBufferPointer<Float>, media: Int64?, generation: Generation) -> Int {
        let frames = buffer.count / channels
        guard frames > 0 else { return 0 }
        var start = media ?? expectedMedia ?? 0
        // A new run starts on a generation change or a real timestamp gap; otherwise media time is derived from
        // the frame count, keeping marks rare and absorbing container timestamp jitter.
        let gap = expectedMedia.map { ($0 - start).magnitude > UInt64(Self.gapTolerance) } ?? true
        if generation != producerGeneration || gap {
            if marks.push(Mark(position: writtenFrames, media: start, generation: generation, isEnd: false)) {
                producerGeneration = generation
            } else if generation != producerGeneration {
                // Samples must not join a stale generation's run.
                return 0
            } else if let expectedMedia {
                // Out of marks: continue the current run rather than drop audio.
                start = expectedMedia
            }
        } else if let expectedMedia {
            start = expectedMedia
        }
        let free = samples.writableCount / channels
        let count = min(frames, free)
        samples.write(UnsafeBufferPointer(rebasing: buffer[0..<(count * channels)]))
        writtenFrames += Int64(count)
        expectedMedia = start + format.nanoseconds(forFrames: Int64(count))
        return count
    }

    /// Marks the end of `generation`; `false` if the mark ring is full (retry later).
    func writeEnd(generation: Generation) -> Bool {
        guard marks.push(Mark(position: writtenFrames, media: expectedMedia ?? 0, generation: generation, isEnd: true)) else {
            return false
        }
        producerGeneration = generation
        expectedMedia = nil
        return true
    }

    // MARK: Consumer (Audio render thread)

    /// The run at the read position, or `nil` if nothing has been written.
    public func segment() -> Segment? {
        var dropped = 0
        while let next = marks.peek(), next.position <= readFrames {
            mark = next
            marks.ring.dropFirst()
            dropped += 1
        }
        if dropped > 0 { marksTaken(dropped) }
        guard let mark else { return nil }
        var frames = samples.readableCount / channels
        if let next = marks.peek() {
            frames = min(frames, Int(next.position - readFrames))
        }
        return Segment(
            generation: mark.generation,
            media: mark.media + format.nanoseconds(forFrames: readFrames - mark.position),
            frames: mark.isEnd ? 0 : frames,
            isEnd: mark.isEnd
        )
    }

    /// Copies `frames` frames of the current segment to `destination`.
    public func read(into destination: UnsafeMutablePointer<Float>, frames: Int) {
        let read = samples.read(into: UnsafeMutableBufferPointer(start: destination, count: frames * channels)) / channels
        readFrames += Int64(read)
        refill.didTake(read, remaining: bufferedFrames)
    }

    /// Drops `frames` frames of the current segment.
    func skip(frames: Int) {
        let skipped = samples.skip(frames * channels) / channels
        readFrames += Int64(skipped)
        refill.didTake(skipped, remaining: bufferedFrames)
    }

    /// Out of line: the Audio render thread's callback inlines `segment`, which rarely takes marks.
    @inline(never)
    private func marksTaken(_ count: Int) {
        marks.refill.didTake(count, remaining: marks.count)
    }
}
