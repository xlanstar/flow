import FlowMedia
public import FlowModuleAPI

/// Frame choice for `audio` sync mode (docs/architecture/engine.md#時鐘與-av-同步): the newest frame with `pts ≤ t`,
/// with hysteresis at frame boundaries so clock jitter does not flip the cadence. Render thread only; allocation-free.
@_spi(Benchmark) public struct FrameSelector: Sendable {
    /// Frame on screen (or about to be).
    public private(set) var current: VideoFrame?
    /// PTS of `current` in nanoseconds.
    public private(set) var currentPTS: Int64 = 0
    /// Frames skipped by the last `select` because a later frame was already due.
    public private(set) var dropped = 0
    private var generation: Generation = 0
    // Which way an ambiguous boundary (|t − pts| < margin) resolves; fixed on the first one so the cadence stays stable.
    private var advancesAtBoundary: Bool?

    public init() {}

    /// Advances to the frame due at `time`; returns whether `current` changed.
    /// - Parameters:
    ///   - time: Media time (ns) at which the next image becomes visible.
    ///   - running: Whether the clock runs; when stopped only the first frame of a generation is taken.
    ///   - margin: Hysteresis half-width (ns), e.g. a quarter refresh interval.
    public mutating func select(from queue: FrameQueue, generation: Generation, time: Int64, running: Bool, margin: Int64) -> Bool {
        dropped = 0
        if generation != self.generation {
            self.generation = generation
            advancesAtBoundary = nil
        }
        queue.dropStale(current: generation)

        let raw = generation.rawValue
        if current?.generation != raw {
            // Show the first frame of a new generation at once (start, seek), even before the clock runs, and for this
            // vsync even if the clock already ran past it (the Render thread was late): the next vsync catches up.
            guard let first = queue.peek(), first.generation == raw else { return false }
            current = queue.pop()
            currentPTS = first.pts.nanoseconds
            return true
        }
        guard running else { return false }

        var advanced = 0
        while let next = queue.peek(), next.generation == raw {
            let pts = next.pts.nanoseconds
            let distance = time - pts
            let due: Bool
            if distance >= margin {
                due = true
            } else if distance <= -margin {
                due = false
            } else {
                if advancesAtBoundary == nil { advancesAtBoundary = distance >= 0 }
                due = advancesAtBoundary ?? true
            }
            guard due else { break }
            current = queue.pop()
            currentPTS = pts
            advanced += 1
        }
        dropped = max(advanced - 1, 0)
        return advanced > 0
    }

    /// PTS (nanoseconds) of the frame a forward frame step in `generation` shows (docs/architecture/engine.md#逐幀): the
    /// first queued, once `current` is of the generation; `nil` if none is queued yet. Drops older generations' frames.
    public func nextStepPTS(in queue: FrameQueue, generation: Generation) -> Int64? {
        queue.dropStale(current: generation)
        let raw = generation.rawValue
        guard current?.generation == raw, let next = queue.peek(), next.generation == raw else { return nil }
        return next.pts.nanoseconds
    }

    /// A forward frame step: makes the frame `nextStepPTS` returned `current`; returns whether there was one.
    public mutating func step(from queue: FrameQueue, generation: Generation) -> Bool {
        guard let pts = nextStepPTS(in: queue, generation: generation) else { return false }
        current = queue.pop()
        currentPTS = pts
        dropped = 0
        return true
    }

    /// Forgets the current frame (new media).
    public mutating func reset() {
        current = nil
        currentPTS = 0
        advancesAtBoundary = nil
    }
}
