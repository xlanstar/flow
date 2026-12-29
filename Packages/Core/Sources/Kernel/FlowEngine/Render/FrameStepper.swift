/// Forward frame steps from the `FrameQueue` (docs/architecture/engine.md#frame-stepping): while the clock is stopped, each step the
/// control plane requested takes the next queued frame and holds the clock at it through the `SyncController`. Render
/// thread only; lock- and allocation-free.
final class FrameStepper {
    private let shared: PlaybackAtomics
    private let sync: SyncController
    /// `sync.clock`, held here so a read does not retain it.
    private let clock: PlaybackClock
    private var generation: Generation = 0
    /// Steps done in `generation`.
    private var done: UInt32 = 0
    /// After the last `step`: a step waits for its frame or for a clock write to succeed, so vsync must not stop.
    private(set) var isPending = false

    init(shared: PlaybackAtomics, sync: SyncController) {
        self.shared = shared
        self.sync = sync
        clock = sync.clock
    }

    /// The clock is stopped: takes the next queued frame of `generation` for a pending step and returns its PTS, or
    /// `nil` if nothing stepped. Without a queued frame the step waits for the decoder, or, once every frame was queued,
    /// completes on the last frame. `catchingUp`: from `RenderLoop.catchUp`, which does not draw.
    func step(_ frames: FrameScheduler, generation: Generation, catchingUp: Bool) -> Int64? {
        if generation != self.generation {
            self.generation = generation
            done = 0
        }
        // Before the state it decides from, so a play or seek after it makes the clock write fail.
        let version = clock.currentVersion
        isPending = shared.frameSteps.isPending(after: done, in: generation)
        guard isPending else { return nil }
        guard let pts = frames.nextStepPTS(generation: generation) else {
            // Frames are queued before the end is set, so an empty queue after it stays empty.
            if shared.videoEnded.isSet(for: generation), frames.nextStepPTS(generation: generation) == nil { complete() }
            return nil
        }
        // A failed write leaves the step pending: a seek makes it moot, a play cancels it, and anything else retries.
        guard sync.stepped(to: pts, generation: generation, since: version) else { return nil }
        frames.step(generation: generation, catchingUp: catchingUp)
        complete()
        return pts
    }

    private func complete() {
        done &+= 1
        shared.frameSteps.didStep(done, in: generation)
        isPending = shared.frameSteps.isPending(after: done, in: generation)
    }
}
