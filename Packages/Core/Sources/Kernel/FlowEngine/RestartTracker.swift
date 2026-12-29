import FlowMedia

/// Decides from progress snapshots when a load or seek restarts playback and when playback ends
/// (docs/architecture/engine.md#state-machine-and-seeking). The caller supplies the progress and the time.
struct RestartTracker {
    struct Events: OptionSet, Sendable {
        let rawValue: UInt8
        /// The pending load or seek is ready: the first frame is shown and, if running, audio started.
        static let restarted = Events(rawValue: 1 << 0)
        /// Running with nothing pending, every track has played out.
        static let ended = Events(rawValue: 1 << 1)
    }

    /// How long a queued first frame waits for the display to draw it (nanoseconds).
    let displayWaitLimit: Int64
    /// A load or seek has not restarted playback yet.
    private(set) var isPending = false
    /// When the pending restart first had a frame queued.
    private var frameQueuedAt: HostTime?

    /// - Parameter displayWaitLimit: Seconds (`EngineConfiguration.displayWaitLimit`).
    init(displayWaitLimit: Double) {
        self.displayWaitLimit = Int64(displayWaitLimit * 1e9)
    }

    /// A load or seek started a generation.
    mutating func begin() {
        isPending = true
        frameQueuedAt = nil
    }

    /// The media was unloaded.
    mutating func cancel() {
        isPending = false
        frameQueuedAt = nil
    }

    /// - Parameters:
    ///   - running: Playback should run: playing, or seeking to resume playing.
    ///   - displaying: A display pipeline draws the frames.
    mutating func update(_ progress: PlaybackProgress, at now: HostTime, running: Bool, displaying: Bool) -> Events {
        var events: Events = []
        if isPending, isReady(progress, at: now, running: running, displaying: displaying) {
            cancel()
            events.insert(.restarted)
        }
        let videoDone = !progress.hasVideo || progress.videoDrained
        let audioDone = !progress.hasAudio || progress.audioDrained
        if running, !isPending, videoDone, audioDone { events.insert(.ended) }
        return events
    }

    private mutating func isReady(_ progress: PlaybackProgress, at now: HostTime, running: Bool, displaying: Bool) -> Bool {
        if progress.videoQueued, frameQueuedAt == nil { frameQueuedAt = now }
        // A queued frame counts as shown without a display pipeline yet (target not laid out), or once the display had
        // `displayWaitLimit` to draw it (throttled display link, e.g. an occluded window).
        let displayLate = frameQueuedAt.map { now.nanoseconds(since: $0) >= displayWaitLimit } ?? false
        let videoReady = !progress.hasVideo || progress.videoDisplayed || progress.videoDrained
            || (progress.videoQueued && (!displaying || displayLate))
        // Audio that has ended no longer drives the clock.
        let audioReady = !running || progress.clockDriver != .audio || progress.audioStarted
        return videoReady && audioReady
    }
}
