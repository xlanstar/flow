import FlowMedia
import Synchronization

/// What runs the clock in a generation (docs/architecture/engine.md#clock-and-av-sync).
enum ClockDriver {
    /// The Audio render thread steers it toward the audio heard.
    case audio
    /// It runs on host time: no audio track, or its audio has ended.
    case host
    /// display-resample: the Render thread runs it at the display's cadence and audio follows it.
    case display

    init(hasAudio: Bool, audioDrained: Bool) {
        self = hasAudio && !audioDrained ? .audio : .host
    }
}

/// The only writer of one media's `PlaybackClock` (docs/architecture/engine.md#clock-and-av-sync): the control plane holds,
/// pauses, and changes the rate; while playing, the generation's `ClockDriver` starts and runs the clock.
///
/// A data-plane write is based on a `ClockVersion` read before the state it decides from, and fails if anything was
/// written since, so it never undoes a pause or a seek; the caller tries again with its next callback or vsync.
// Not final only so tests can subclass it to interpose on `displayTick`; every other member is final. @unchecked, as a
// non-final class cannot be checked: its stored properties are immutable and Sendable.
@_spi(Benchmark) public class SyncController: @unchecked Sendable {
    public final let clock: PlaybackClock
    private let shared: PlaybackAtomics

    public init(clock: PlaybackClock, shared: PlaybackAtomics) {
        self.clock = clock
        self.shared = shared
    }

    final func driver(in generation: Generation) -> ClockDriver {
        // Only while running: a stopped clock is started by audio or the host driver, as without the display.
        if isDisplayDriven(generation) { return .display }
        return ClockDriver(hasAudio: shared.hasAudio, audioDrained: shared.audioDrained.isSet(for: generation))
    }

    /// The Render thread's lock is set for `generation` and the clock runs.
    @inline(__always)
    final func isDisplayDriven(_ generation: Generation) -> Bool {
        let lock = shared.displayLock
        return lock.isLocked && lock.generation == generation && clock.anchor().isRunning
    }

    // MARK: Control plane

    /// Holds the clock at `media` (nanoseconds) until playback starts: a new media at zero, a seek at its target.
    final func hold(at media: Int64) {
        clock.hold(at: media)
    }

    /// Playback runs once the current generation is ready. The host driver starts the clock now if it can; otherwise
    /// the first audio samples or the display's next vsync start it.
    final func play() {
        shared.playing.store(true, ordering: .releasing)
        let generation = shared.currentGeneration
        clock.update { current in
            guard let start = hostStart(from: current, generation: generation) else { return nil }
            shared.clockStarted.setIfNewer(generation)
            return start
        }
    }

    /// Stops the clock at the current media time; audio and the display leave it stopped.
    final func pause() {
        shared.playing.store(false, ordering: .releasing)
        clock.pause()
    }

    /// The media time to report: the clock, never before where the current generation starts.
    final var position: MediaTime {
        let now = clock.now()
        // Audio starts the clock where its first samples are heard, one output latency ahead, so until then the clock
        // reads up to that early; the clock itself stays unclamped, as steering re-anchors from it.
        guard let start = shared.startTime(of: shared.currentGeneration) else { return now }
        return max(now, MediaTime(nanoseconds: start))
    }

    final func setRate(_ rate: Double) {
        shared.rateBits.store(rate.bitPattern, ordering: .relaxed)
        guard shared.isPlaying else {
            // A held or paused clock takes the rate when it starts.
            clock.changeRate(to: rate)
            return
        }
        // Always writes, the same anchor if stopped: a start by audio or the display that read the old rate then fails
        // and is tried again with the new one.
        clock.update { current in
            guard current.isRunning else { return current }
            let host = clock.hostClock.now()
            return ClockAnchor(hostTime: host, media: current.media(at: host), rate: rate)
        }
    }

    // MARK: Video

    /// Video decode thread or decoder callback: the first frame of `generation`, at `firstPTS`, is about to be queued.
    /// Paused before the generation's clock ever ran, holds the clock where the generation starts, the frame on screen
    /// after a keyframe seek, so the position follows it before it is drawn.
    final func videoQueued(_ generation: Generation, firstPTS: Int64) {
        let version = clock.currentVersion
        guard !shared.isPlaying, !shared.clockStarted.isSet(for: generation),
              let start = shared.startTime(of: generation, firstVideoPTS: firstPTS) else { return }
        let current = clock.anchor()
        guard !current.isRunning, current.media != start else { return }
        // A failed write means a newer seek or a play, which supersede the hold.
        clock.trySet(ClockAnchor(hostTime: current.hostTime, media: start, rate: 0), since: version)
    }

    /// Render thread: the display found the clock stopped in `snapshot`. Starts it on host time if the host driver runs
    /// `generation` and playback runs. Returns `false` if that write failed, to be tried again.
    final func displayFoundClockStopped(_ snapshot: ClockSnapshot, generation: Generation) -> Bool {
        guard let start = hostStart(from: snapshot.anchor, generation: generation) else { return true }
        guard clock.trySet(start, since: snapshot.version) else { return false }
        shared.clockStarted.setIfNewer(generation)
        return true
    }

    /// Render thread: a forward frame step showed the frame at `pts` of `generation` (docs/architecture/engine.md#frame-stepping).
    /// Holds the clock there and makes it the generation's resume point, unless playback runs, the generation is no longer
    /// current, or anything wrote the clock since `version` (a play or seek); returns whether it did.
    final func stepped(to pts: Int64, generation: Generation, since version: ClockVersion) -> Bool {
        guard !shared.isPlaying, shared.currentGeneration == generation, clock.trySet(
            ClockAnchor(hostTime: clock.hostClock.now(), media: pts, rate: 0),
            since: version
        ) else { return false }
        shared.resumePoint.store(pts, generation: generation)
        return true
    }

    // MARK: Display (Render thread)

    /// display-resample locks: the clock runs on at `rate` from its media time now, unless anything wrote it since
    /// `version`. Returns the version written, which only this lock's later writes may follow.
    final func displayLocked(rate: Double, since version: ClockVersion) -> ClockVersion? {
        displayTick(rate: rate, since: version)
    }

    /// display-resample corrects the clock's rate, keeping its media time continuous; as `displayLocked`.
    func displayTick(rate: Double, since version: ClockVersion) -> ClockVersion? {
        let host = clock.hostClock.now()
        let anchor = ClockAnchor(hostTime: host, media: clock.anchor().media(at: host), rate: rate)
        // `trySet` publishes the next version, and nothing writes between.
        return clock.trySet(anchor, since: version) ? ClockVersion(rawValue: version.rawValue &+ 1) : nil
    }

    /// display-resample unlocked `generation` without a write since `version`: unless audio drives it now, puts the
    /// running clock back at the playback rate, as `audioEnded` does.
    final func displayUnlocked(generation: Generation, since version: ClockVersion) {
        guard driver(in: generation) == .host else { return }
        audioEnded(since: version)
    }

    // MARK: Audio render thread

    /// The audio driver: `media` is heard at `host`; pulls the clock toward it (`PlaybackClock.steer`), which starts it in
    /// `generation` if stopped.
    @inline(__always)
    final func audioHeard(_ media: Int64, at host: HostTime, generation: Generation, resync: Bool, since version: ClockVersion) {
        audioHeard(media, at: host, speed: 1, generation: generation, resync: resync, since: version)
    }

    /// `audioHeard`, with audio played at `speed` times the playback rate (resampled).
    @inline(__always)
    // swiftlint:disable:next function_parameter_count - The render's results, passed in registers.
    final func audioHeard(_ media: Int64, at host: HostTime, speed: Double, generation: Generation, resync: Bool, since version: ClockVersion) {
        if clock.steer(toward: media, heardAt: host, rate: shared.rate * speed, resync: resync, since: version),
           !shared.clockStarted.isSet(for: generation) {
            shared.clockStarted.setIfNewer(generation)
        }
    }

    /// The audio driver: real audio stops at `host` (underrun); holds the clock at `media`, the end of the samples heard,
    /// or where it is then. The next samples start it again.
    final func audioStopped(at host: HostTime, media: Int64?, generation: Generation, since version: ClockVersion) {
        let current = clock.anchor()
        guard media != nil || current.isRunning else { return }
        let anchor = ClockAnchor(hostTime: host, media: media ?? current.media(at: host), rate: 0)
        if clock.trySet(anchor, since: version), media != nil { shared.clockStarted.setIfNewer(generation) }
    }

    /// The audio driver: the generation's audio has ended, so the host driver runs the clock on. Puts a running clock back
    /// at the playback rate, as the host driver only starts a stopped one and would keep the last slew.
    final func audioEnded(since version: ClockVersion) {
        let current = clock.anchor()
        let rate = shared.rate
        guard current.isRunning, current.rate != rate else { return }
        let host = clock.hostClock.now()
        clock.trySet(ClockAnchor(hostTime: host, media: current.media(at: host), rate: rate), since: version)
    }

    // MARK: Host driver

    /// The anchor that starts the stopped clock `current` on host time, or `nil` unless the host driver runs
    /// `generation`, playback runs, and the video side allows the start.
    private func hostStart(from current: ClockAnchor, generation: Generation) -> ClockAnchor? {
        guard !current.isRunning, shared.isPlaying, driver(in: generation) == .host, shared.videoAllowsStart(generation)
        else { return nil }
        var start = current.media
        // First start of the generation: begin at the frame actually shown (keyframe seeks land early).
        if !shared.clockStarted.isSet(for: generation) { start = shared.startTime(of: generation) ?? start }
        return ClockAnchor(hostTime: clock.hostClock.now(), media: start, rate: shared.rate)
    }
}
