public import Synchronization

/// Atomics shared by the control plane and the data-plane threads of one loaded media.
///
/// Per-generation facts are stored as the generation they belong to, so a seek invalidates them without a reset.
/// Each field has a single writer, noted below.
@_spi(Benchmark) public final class PlaybackAtomics: Sendable {
    let statistics: PlaybackStatistics
    /// Control plane, before threads start. Which tracks play.
    private let videoEnabled = Atomic<Bool>(false)
    private let audioEnabled = Atomic<Bool>(false)

    /// Control plane. Current seek; data published for older generations is stale.
    private let epoch = AtomicSeekEpoch(.initial)
    /// Control plane. Tells every data-plane thread to exit.
    let stopping = Atomic<Bool>(false)
    /// `SyncController`, control plane. Playback runs once the generation is ready: audio may start and the clock run;
    /// `false` while paused or stopped.
    public let playing = Atomic<Bool>(false)
    /// `SyncController`, control plane. Nominal playback rate (`Double` bits).
    let rateBits = Atomic<UInt64>(1.0.bitPattern)
    /// Control plane. Linear output gain, 0...1 (`Float` bits); `AudioRenderer` applies it.
    public let volumeBits = Atomic<UInt32>(Float(1).bitPattern)
    /// Control plane. `audio.normalize`: the Audio decode thread measures loudness and `AudioRenderer` applies
    /// `loudnessGain`.
    public let normalizing = Atomic<Bool>(false)
    /// Audio decode thread. Linear gain to the loudness target (`Float` bits); 1 until measured.
    public let loudnessGainBits = Atomic<UInt32>(Float(1).bitPattern)

    /// `FrameQueueWriter`. First queued frame of `videoReady` and its PTS (written first).
    let videoFirstPTS = Atomic<Int64>(0)
    let videoReady = GenerationFlag()
    /// `FrameQueueWriter`. Every frame of the generation is in the `FrameQueue`.
    let videoEnded = GenerationFlag()
    /// Audio decode thread. All samples of the generation are in the PCM ring.
    let audioDecodeEnded = GenerationFlag()
    /// Render thread. A frame of the generation was rendered.
    let displayed = GenerationFlag()
    /// Render thread. The frame on screen, or to be drawn next: its PTS and generation, for a frame step to start from.
    let shownFrame = AtomicFrameTime()
    /// Control plane (requested) and Render thread (done). Forward frame steps served from the `FrameQueue`.
    let frameSteps = FrameSteps()
    /// `SyncController`, Render thread. Where the clock holds after the generation's last forward frame step: playback,
    /// audio, and subtitles resume there (docs/architecture/engine.md#frame-stepping).
    let resumePoint = AtomicFrameTime()
    /// Render thread. The last frame of the generation has been shown for its duration.
    let videoDrained = GenerationFlag()
    /// Audio render thread. Audio of the generation started and anchored the clock.
    let audioStarted = GenerationFlag()
    /// Audio render thread. Every sample of the generation was played.
    let audioDrained = GenerationFlag()
    /// `SyncController`, after starting the clock (on any thread, so with `setIfNewer`). The clock ran in the
    /// generation, so it resumes where it stopped.
    let clockStarted = GenerationFlag()
    /// Render thread. How long the frame on screen has been due with no next frame queued, in microseconds (low 32 bits),
    /// in the generation of the high 32 bits: how far Video decode falls behind, for it to decide what to skip.
    private let videoLagBits = Atomic<UInt64>(0)
    /// Render thread. display-resample (`DisplayLock`): whether the display drives the clock, or may soon.
    private let displayLockBits = Atomic<UInt64>(0)
    /// Audio render thread, before the clock write it makes: following the display failed (underrun, discontinuity,
    /// error over the limit); the Render thread unlocks and waits longer to lock again.
    let displaySyncFaults = Atomic<UInt32>(0)
    /// Audio render thread: drift correction stayed at its limit; the Render thread unlocks as after a fault, but it is
    /// not one.
    let displaySyncDriftLimits = Atomic<UInt32>(0)
    /// Control plane, at `AudioSourceProxy.install` (output stopped): the renderer plays passthrough bursts, which
    /// cannot follow the display.
    let audioPassthrough = Atomic<Bool>(false)
    /// Audio render thread, while the display may lock, as audio drives the clock or follows the display: the clock's
    /// error against the audio heard, in microseconds (low 32 bits), in the generation of the high 32 bits.
    private let audioClockErrorBits = Atomic<UInt64>(0)

    public init(statistics: PlaybackStatistics) {
        self.statistics = statistics
    }

    var hasVideo: Bool { videoEnabled.load(ordering: .relaxed) }
    var hasAudio: Bool { audioEnabled.load(ordering: .relaxed) }

    /// Control plane, before any data-plane thread starts (thread start orders it).
    func setTracks(video: Bool, audio: Bool) {
        videoEnabled.store(video, ordering: .relaxed)
        audioEnabled.store(audio, ordering: .relaxed)
    }

    /// The current seek: its generation, target, and landing at once.
    @inline(__always)
    var seek: SeekEpoch { epoch.load() }

    @inline(__always)
    var currentGeneration: Generation { epoch.load().generation }

    /// Control plane. Starts the next generation, seeking to `target` (nanoseconds); returns it.
    func beginGeneration(seekingTo target: Int64, landing: SeekLanding) -> Generation {
        let next = epoch.load().generation.next
        epoch.store(SeekEpoch(generation: next, target: target, landing: landing))
        return next
    }

    /// Control plane. The data plane's progress in the current generation.
    func progress() -> PlaybackProgress {
        let generation = currentGeneration
        return PlaybackProgress(
            hasVideo: hasVideo,
            hasAudio: hasAudio,
            videoQueued: videoReady.isSet(for: generation),
            videoDisplayed: displayed.isSet(for: generation),
            videoDrained: videoDrained.isSet(for: generation),
            audioStarted: audioStarted.isSet(for: generation),
            audioDrained: audioDrained.isSet(for: generation)
        )
    }

    @inline(__always)
    var isPlaying: Bool { playing.load(ordering: .acquiring) }

    @inline(__always)
    var rate: Double { Double(bitPattern: rateBits.load(ordering: .relaxed)) }

    @inline(__always)
    var volume: Float { Float(bitPattern: volumeBits.load(ordering: .relaxed)) }

    @inline(__always)
    var loudnessGain: Float { Float(bitPattern: loudnessGainBits.load(ordering: .relaxed)) }

    @inline(__always)
    var isNormalizing: Bool { normalizing.load(ordering: .relaxed) }

    @inline(__always)
    var isStopping: Bool { stopping.load(ordering: .acquiring) }

    /// Where playback of the current generation starts (nanoseconds), or `nil` until known, or if `generation` is no
    /// longer current: the resume point after a frame step; else the seek target if the clock starts there
    /// (`SeekLanding.clockStartsAtTarget`), else the first video frame, else the seek target.
    func startTime(of generation: Generation) -> Int64? {
        startTime(of: generation, firstVideoPTS: videoReady.isSet(for: generation) ? videoFirstPTS.load(ordering: .relaxed) : nil)
    }

    /// `startTime(of:)` with the first video frame at `firstVideoPTS`, for `FrameQueueWriter` before it publishes the frame.
    func startTime(of generation: Generation, firstVideoPTS: Int64?) -> Int64? {
        let seek = seek
        guard seek.generation == generation else { return nil }
        if let resume = resumePoint.pts(in: generation) { return resume }
        if seek.landing.clockStartsAtTarget || !hasVideo { return seek.target }
        if let firstVideoPTS { return firstVideoPTS }
        // Video ended without a frame (seek past its end); fall back to the target.
        if videoEnded.isSet(for: generation) { return seek.target }
        return nil
    }

    /// Whether the video side lets playback start in `generation`.
    func videoAllowsStart(_ generation: Generation) -> Bool {
        !hasVideo || videoReady.isSet(for: generation) || videoEnded.isSet(for: generation)
    }

    /// Render thread. Publishes the video lag (nanoseconds, at least 0) of `generation`.
    @inline(__always)
    func publishVideoLag(_ nanoseconds: Int64, generation: Generation) {
        let microseconds = UInt64(min(max(nanoseconds / 1000, 0), Int64(UInt32.max)))
        videoLagBits.store(UInt64(generation.rawValue) << 32 | microseconds, ordering: .relaxed)
    }

    /// Video decode thread. The video lag in `generation` (nanoseconds); 0 until the Render thread publishes one for it.
    func videoLag(in generation: Generation) -> Int64 {
        let bits = videoLagBits.load(ordering: .relaxed)
        guard UInt32(truncatingIfNeeded: bits >> 32) == generation.rawValue else { return 0 }
        return Int64(bits & 0xFFFF_FFFF) * 1000
    }

    /// Any thread. The Render thread's display-resample state.
    @inline(__always)
    public var displayLock: DisplayLock { DisplayLock(bits: displayLockBits.load(ordering: .acquiring)) }

    /// Any thread. The display has a cadence: a hint, checked before reading `displayLock`.
    @inline(__always)
    var isDisplayArmed: Bool { displayLockBits.load(ordering: .relaxed) & DisplayLock.armedBit != 0 }

    /// Render thread.
    public func publishDisplayLock(_ lock: DisplayLock) {
        displayLockBits.store(lock.bits, ordering: .releasing)
    }

    /// Audio render thread. Publishes the clock's error against the audio heard (nanoseconds) in `generation`.
    @inline(__always)
    func publishAudioClockError(_ nanoseconds: Int64, generation: Generation) {
        let microseconds = UInt64(min(nanoseconds.magnitude / 1000, UInt64(UInt32.max)))
        audioClockErrorBits.store(UInt64(generation.rawValue) << 32 | microseconds, ordering: .relaxed)
    }

    /// Render thread. The clock's error against the audio heard in `generation` (nanoseconds, at least 0); `nil` until
    /// the Audio render thread publishes one for it.
    func audioClockError(in generation: Generation) -> Int64? {
        let bits = audioClockErrorBits.load(ordering: .relaxed)
        guard UInt32(truncatingIfNeeded: bits >> 32) == generation.rawValue else { return nil }
        return Int64(bits & 0xFFFF_FFFF) * 1000
    }

    /// What display-resample does now, for the statistics. The lock first: the Render thread stores the cadence and
    /// speed before it publishes one, and resets them after the unlock (0 refreshes per frame reads as `nil`). The audio
    /// speed outlives the media, so without audio it is 1.
    func displaySyncStatistics() -> DisplaySyncStatistics {
        let lock = displayLock
        let locked = lock.isLocked && lock.generation == currentGeneration
        let vsyncsPerFrame = Double(bitPattern: statistics.vsyncsPerFrameBits.load(ordering: .relaxed))
        return DisplaySyncStatistics(
            isLocked: locked,
            videoSpeed: locked ? Double(bitPattern: statistics.videoSpeedBits.load(ordering: .relaxed)) : 1,
            audioSpeed: locked && hasAudio ? Double(bitPattern: statistics.audioSpeedBits.load(ordering: .relaxed)) : 1,
            vsyncsPerFrame: locked && vsyncsPerFrame > 0 ? vsyncsPerFrame : nil,
            slips: statistics.displaySyncSlips.load(ordering: .relaxed),
            faults: UInt64(displaySyncFaults.load(ordering: .relaxed))
        )
    }
}

/// The Render thread's display-resample state in one atomic (docs/architecture/engine.md#clock-and-av-sync). `isArmed`: the
/// display has a cadence, so the Audio render thread keeps its resampler's history; `isLocked`: the display drives the
/// clock of `generation`, the lock numbered `serial`.
@_spi(Benchmark) public struct DisplayLock: Equatable {
    public var generation: Generation
    /// Low 30 bits; counts the locks, so a lock the Audio render thread left is told from the next.
    public var serial: UInt32
    public var isArmed: Bool
    public var isLocked: Bool

    public init(generation: Generation, serial: UInt32, isArmed: Bool, isLocked: Bool) {
        self.generation = generation
        self.serial = serial & Self.serialMask
        self.isArmed = isArmed
        self.isLocked = isLocked
    }

    init(bits: UInt64) {
        generation = Generation(UInt32(truncatingIfNeeded: bits >> 32))
        serial = UInt32(truncatingIfNeeded: bits >> 2) & Self.serialMask
        isArmed = bits & Self.armedBit != 0
        isLocked = bits & 1 != 0
    }

    private static let serialMask: UInt32 = (1 << 30) - 1
    static let armedBit: UInt64 = 2

    var bits: UInt64 {
        UInt64(generation.rawValue) << 32 | UInt64(serial & Self.serialMask) << 2 | (isArmed ? Self.armedBit : 0) | (isLocked ? 1 : 0)
    }
}

/// display-resample, read at once, behind `PlayerStatistics.sync`.
struct DisplaySyncStatistics: Equatable {
    /// The display drives the clock (`display-resample`); otherwise `audio`.
    var isLocked: Bool
    /// Measured video speed over the played frame rate; 1 unless locked.
    var videoSpeed: Double
    /// Source frames per output frame the audio resamples at; 1 unless locked.
    var audioSpeed: Double
    /// Refreshes per frame (p/q); `nil` unless locked.
    var vsyncsPerFrame: Double?
    /// Times the refresh lattice was re-derived from the clock.
    var slips: UInt64
    /// Times following the display failed on the Audio render thread.
    var faults: UInt64
}

/// What the data plane has done in the current generation, read at one time.
struct PlaybackProgress: Sendable, Hashable {
    var hasVideo: Bool
    var hasAudio: Bool
    /// The first frame is in the `FrameQueue`.
    var videoQueued = false
    /// A frame was rendered.
    var videoDisplayed = false
    /// The last frame has been shown for its duration.
    var videoDrained = false
    /// Audio started and anchored the clock.
    var audioStarted = false
    /// Every sample was played.
    var audioDrained = false

    var clockDriver: ClockDriver { ClockDriver(hasAudio: hasAudio, audioDrained: audioDrained) }
}
