import FlowModuleAPI
import Synchronization

/// Which frame each vsync shows: with the `audio` and `host` drivers, `FrameSelector`'s newest frame due at the display
/// time. Counts the frames skipped as dropped, including one that `catchUp` chose or whose render was deferred and that
/// is replaced before it is drawn.
/// Render thread only.
final class FrameScheduler {
    let queue: FrameQueue
    @exclusivity(unchecked) private var selector = FrameSelector()
    private let statistics: PlaybackStatistics
    /// Generation of `current` while `catchUp` chose it or its render was deferred, and nothing drew it yet; `nil`
    /// otherwise.
    @exclusivity(unchecked) private var undrawnGeneration: UInt32?

    init(queue: FrameQueue, statistics: PlaybackStatistics) {
        self.queue = queue
        self.statistics = statistics
    }

    /// The frame on screen, or to be drawn next.
    var current: VideoFrame? { selector.current }

    /// PTS of `current` in nanoseconds.
    var currentPTS: Int64 { selector.currentPTS }

    /// Takes the frame due at `time`; returns whether `current` changed.
    /// - Parameter margin: Hysteresis half-width (nanoseconds), e.g. a quarter refresh interval.
    @inline(__always)
    func advance(generation: Generation, time: DisplayTimebase.Time, margin: Int64) -> Bool {
        let changed = selector.select(from: queue, generation: generation, time: time.media, running: time.isRunning, margin: margin)
        var dropped = selector.dropped
        if changed, let undrawn = undrawnGeneration {
            // Not when a seek discarded it, as `FrameQueue.dropStale` does not count the frames it discards.
            if undrawn == generation.rawValue { dropped &+= 1 }
            undrawnGeneration = nil
        }
        if dropped > 0 {
            statistics.framesDropped.wrappingAdd(UInt64(dropped), ordering: .relaxed)
        }
        return changed
    }

    /// Vsync stalled: takes the frame due at `time` without drawing it; returns whether `current` changed.
    func catchUp(generation: Generation, time: DisplayTimebase.Time) -> Bool {
        guard advance(generation: generation, time: time, margin: 0) else { return false }
        undrawnGeneration = generation.rawValue
        return true
    }

    /// PTS of the frame a forward frame step in `generation` takes; `nil` if none is queued yet.
    func nextStepPTS(generation: Generation) -> Int64? {
        selector.nextStepPTS(in: queue, generation: generation)
    }

    /// A forward frame step takes the frame `nextStepPTS` returned; while `catchingUp`, it counts like a frame `catchUp`
    /// chose.
    func step(generation: Generation, catchingUp: Bool) {
        guard selector.step(from: queue, generation: generation) else { return }
        if undrawnGeneration == generation.rawValue {
            statistics.framesDropped.wrappingAdd(1, ordering: .relaxed)
        }
        undrawnGeneration = catchingUp ? generation.rawValue : nil
    }

    /// `current` was drawn.
    @inline(__always)
    func didDraw() {
        undrawnGeneration = nil
    }

    /// The render of `current`, chosen at this vsync, was deferred.
    func didDefer(generation: Generation) {
        undrawnGeneration = generation.rawValue
    }
}
