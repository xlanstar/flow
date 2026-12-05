import FlowMedia
import FlowModuleAPI

/// What the display did with the generation's video, published in `PlaybackAtomics`: the frame chosen; a frame was
/// displayed; video drained (every frame queued and the last one shown for its duration); and how far behind decoding
/// falls, for the Video decode thread. Render thread only.
final class VideoProgress {
    private let shared: PlaybackAtomics
    /// A frame's nominal duration (nanoseconds): a next frame due later than this after the current one is late.
    private var frameInterval: Int64
    /// Last published lag, so an unchanged one is not stored again.
    private var lag: Int64 = 0
    private var lagGeneration: Generation = 0

    init(shared: PlaybackAtomics, frameInterval: Int64) {
        self.shared = shared
        self.frameInterval = frameInterval
    }

    func setFrameInterval(_ interval: Int64) {
        frameInterval = interval
    }

    @inline(__always)
    func isDisplayed(_ generation: Generation) -> Bool {
        shared.displayed.isSet(for: generation)
    }

    @inline(__always)
    func isDrained(_ generation: Generation) -> Bool {
        shared.videoDrained.isSet(for: generation)
    }

    /// `frames` chose its `current` frame in `generation`; a frame step starts from it.
    @inline(__always)
    func didSelect(_ frames: FrameScheduler, generation: Generation) {
        shared.shownFrame.store(frames.currentPTS, generation: generation)
    }

    /// A frame of `generation` was rendered.
    @inline(__always)
    func didDisplay(_ generation: Generation) {
        if !shared.displayed.isSet(for: generation) { shared.displayed.set(generation) }
    }

    /// Publishes the lag and, once the last frame has been due for its duration, `videoDrained`. Returns whether every
    /// frame of `generation` was queued.
    @inline(__always)
    func update(generation: Generation, time: DisplayTimebase.Time, frames: FrameScheduler) -> Bool {
        let ended = shared.videoEnded.isSet(for: generation)
        let empty = frames.queue.isEmpty
        if time.isRunning { publishLag(empty && !ended ? lag(time.media, frames, generation) : 0, generation: generation) }
        guard ended, empty else { return ended }
        // Video is done once the last frame has been on screen for its duration (or there was none).
        let finished = frames.current.map {
            $0.generation != generation.rawValue || time.media >= ($0.pts + $0.duration).nanoseconds
        } ?? true
        if finished, !shared.videoDrained.isSet(for: generation) { shared.videoDrained.set(generation) }
        return ended
    }

    /// How late the next frame is at `media` with none queued: past the current frame's nominal duration.
    private func lag(_ media: Int64, _ frames: FrameScheduler, _ generation: Generation) -> Int64 {
        guard frames.current?.generation == generation.rawValue else { return 0 }
        return max(media - frames.currentPTS - frameInterval, 0)
    }

    @inline(__always)
    private func publishLag(_ lag: Int64, generation: Generation) {
        guard lag != self.lag || generation != lagGeneration else { return }
        self.lag = lag
        lagGeneration = generation
        shared.publishVideoLag(lag, generation: generation)
    }
}
