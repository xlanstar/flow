import FlowModuleAPI
import Synchronization

/// Which frame each vsync shows: with the `audio` and `host` drivers, `FrameSelector`'s newest frame due at the display
/// time; with the `display` driver, the newest up to the lattice's threshold (`DisplaySync`). Counts the frames skipped as dropped, including one whose render
/// was deferred and that is replaced before it
/// is drawn; those `catchUp` takes and never draws count as hidden instead.
/// Render thread only.
final class FrameScheduler {
    let queue: FrameQueue
    @exclusivity(unchecked) private var selector = FrameSelector()
    private let statistics: PlaybackStatistics
    /// `current` while `catchUp` chose it or its render was deferred, and nothing drew it yet; `nil` otherwise.
    /// `isHidden`: `catchUp` chose it.
    @exclusivity(unchecked) private var undrawn: (generation: UInt32, isHidden: Bool)?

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
        select(generation: generation, time: time, margin: margin, catchingUp: false)
    }

    /// display-resample: takes the newest frame with `pts ≤ threshold`, which the lattice already placed between
    /// vsyncs, so without hysteresis; returns whether `current` changed.
    @inline(__always)
    func advance(generation: Generation, upTo threshold: Int64) -> Bool {
        select(generation: generation, time: DisplayTimebase.Time(media: threshold, isRunning: true), margin: 0, catchingUp: false)
    }

    /// Frames the last selection skipped because a later one was already due.
    var dropped: Int { selector.dropped }

    /// Vsync stalled: takes the frame due at `time` without drawing it; returns whether `current` changed.
    func catchUp(generation: Generation, time: DisplayTimebase.Time) -> Bool {
        guard select(generation: generation, time: time, margin: 0, catchingUp: true) else { return false }
        undrawn = (generation.rawValue, true)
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
        countUndrawn(generation: generation)
        undrawn = catchingUp ? (generation.rawValue, true) : nil
    }

    /// `current` was drawn.
    @inline(__always)
    func didDraw() {
        undrawn = nil
    }

    /// The render of `current`, chosen at this vsync, was deferred.
    func didDefer(generation: Generation) {
        undrawn = (generation.rawValue, false)
    }

    @inline(__always)
    private func select(generation: Generation, time: DisplayTimebase.Time, margin: Int64, catchingUp: Bool) -> Bool {
        let changed = selector.select(from: queue, generation: generation, time: time.media, running: time.isRunning, margin: margin)
        if selector.dropped > 0 { count(selector.dropped, hidden: catchingUp) }
        if changed { countUndrawn(generation: generation) }
        return changed
    }

    /// `current` was replaced: counts it if nothing drew it.
    @inline(__always)
    private func countUndrawn(generation: Generation) {
        guard let frame = undrawn else { return }
        undrawn = nil
        // Not when a seek discarded it, as `FrameQueue.dropStale` does not count the frames it discards.
        if frame.generation == generation.rawValue { count(1, hidden: frame.isHidden) }
    }

    @inline(__always)
    private func count(_ frames: Int, hidden: Bool) {
        if hidden {
            statistics.framesHidden.wrappingAdd(UInt64(frames), ordering: .relaxed)
        } else {
            statistics.framesDropped.wrappingAdd(UInt64(frames), ordering: .relaxed)
        }
    }
}
