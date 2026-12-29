import Accelerate
import FlowMedia
public import FlowModuleAPI
import Synchronization

/// Behind the core's `AudioRenderSource`: plays the PCM ring at `PlaybackAtomics.volume` times the loudness gain
/// (docs/architecture/audio.md#loudness-normalization) and reports what is heard to the `SyncController`, whose audio driver runs the
/// clock (docs/architecture/engine.md#clock-and-av-sync). Passthrough bursts play unaltered, or as silence while muted
/// (docs/architecture/audio.md#passthrough). While the display drives the clock, audio follows it instead
/// (`DisplayFollower`).
///
/// Runs on the Audio render thread: only atomics, ring reads, and arithmetic; no locks, allocation, or logging.
// @unchecked: the private state belongs to the Audio render thread.
@_spi(Benchmark) public final class AudioRenderer: @unchecked Sendable {
    let pcm: PCMBuffer
    private let shared: PlaybackAtomics
    private let sync: SyncController
    /// `sync.clock`, held here so a pull reads it without retaining it.
    private let clock: PlaybackClock

    private var generation: Generation = 0
    /// The last `PlaybackAtomics.resumePoint` seen; a new one starts audio again there.
    private var resumePoint: (generation: Generation, pts: Int64) = (0, 0)
    private var started = false
    private var underrun = false
    private var expectedSampleTime: Int64?
    /// Gain applied to the end of the last buffer.
    private var gain: Float = 1
    /// Loudness gain applied to the end of the last buffer.
    private var level: Float = 1
    /// Natural log of the largest rise of `level` per frame.
    private let riseRate: Float
    /// The ring carries passthrough bursts.
    private let passthrough: Bool
    /// display-resample; `nil` for passthrough, which never follows the display.
    let follower: DisplayFollower?
    /// `follower.isActive`, read without a second load.
    private var resampling = false

    /// Fastest rise of the loudness gain; falls apply within a buffer, like volume.
    static let riseDecibelsPerSecond = 3.0

    public init(pcm: PCMBuffer, shared: PlaybackAtomics, sync: SyncController) {
        self.pcm = pcm
        self.shared = shared
        self.sync = sync
        clock = sync.clock
        riseRate = Float(log(10) / 20 * Self.riseDecibelsPerSecond / Double(pcm.format.sampleRate))
        passthrough = pcm.format.passthrough != nil
        follower = passthrough ? nil : DisplayFollower(format: pcm.format)
    }

    /// Control plane, while the output is stopped: tells the Render thread whether audio can follow the display.
    func publishPassthrough() {
        shared.audioPassthrough.store(passthrough, ordering: .relaxed)
    }

    public func render(into buffer: UnsafeMutablePointer<Float>, frameCount: Int, timestamp: AudioTimestamp) -> Bool {
        let channels = pcm.format.channelCount
        // Before the state it decides from, so a pause or seek after it makes the clock write fail.
        let version = clock.currentVersion
        followGeneration()
        followResumePoint()
        let wasStarted = started
        let armed = shared.isPlaying
        // Without a cadence, one relaxed load.
        if resampling || shared.isDisplayArmed, let follower {
            let lock = shared.displayLock
            if resampling || (lock.isArmed && lock.generation == generation) {
                return renderFollowing(
                    into: buffer, frameCount: frameCount, timestamp: timestamp, lock: lock, follower: follower, wasStarted: wasStarted,
                    armed: armed, since: version
                )
            }
        }

        let pulled = pullSamples(into: buffer, frameCount: frameCount, armed: armed)
        if pulled.filled < frameCount {
            (buffer + pulled.filled * channels).update(repeating: 0, count: (frameCount - pulled.filled) * channels)
        }
        let audible = applyOutputGain(to: buffer, filled: pulled.filled, frameCount: frameCount, wasStarted: wasStarted)

        if pulled.reachedEnd {
            shared.audioDrained.set(generation)
        }
        if started, armed {
            updateClock(
                filled: pulled.filled, frameCount: frameCount, firstMedia: pulled.firstMedia, reachedEnd: pulled.reachedEnd,
                timestamp: timestamp, since: version
            )
        }
        expectedSampleTime = timestamp.sampleTime + Int64(frameCount)
        return audible
    }

    /// What one render pulled from the PCM ring.
    private struct Pull {
        var filled = 0
        /// Media time of the first frame pulled.
        var firstMedia: Int64 = 0
        var reachedEnd = false
    }

    /// A new generation starts audio again.
    @inline(__always)
    private func followGeneration() {
        let current = shared.currentGeneration
        guard current != generation else { return }
        generation = current
        started = false
        underrun = false
        if resampling { follower?.flush() }
    }

    /// Reads up to `frameCount` frames of the current generation into `buffer`: skips older runs, trims to the start, and
    /// stops at a gap, the end, or while not armed.
    /// - Parameter recording: Records where each run starts in `follower`'s source frames.
    @inline(__always)
    private func pullSamples(into buffer: UnsafeMutablePointer<Float>, frameCount: Int, armed: Bool, recording: Bool = false) -> Pull {
        let channels = pcm.format.channelCount
        var pulled = Pull()
        while pulled.filled < frameCount {
            guard let segment = pcm.segment() else { break }
            if segment.generation != generation {
                // Older runs are skipped; a stale end mark means the new generation has not arrived yet.
                guard segment.generation.isOlder(than: generation), !segment.isEnd, segment.frames > 0 else { break }
                pcm.skip(frames: segment.frames)
                continue
            }
            if segment.isEnd {
                pulled.reachedEnd = true
                break
            }
            guard segment.frames > 0, armed else { break }
            if !started {
                switch start(at: segment) {
                case .waiting: return pulled
                case .trimmed: continue
                case .started: break
                }
            }
            let count = min(segment.frames, frameCount - pulled.filled)
            if pulled.filled == 0 { pulled.firstMedia = segment.media }
            if recording, let follower { follower.record(media: segment.media, at: follower.segments.pulled + pulled.filled) }
            pcm.read(into: buffer + pulled.filled * channels, frames: count)
            pulled.filled += count
        }
        return pulled
    }

    private enum StartStep {
        /// Video does not allow the start yet.
        case waiting
        /// Frames before the start were skipped.
        case trimmed
        case started
    }

    /// Starts the generation's audio at `segment` once video allows it.
    @inline(__always)
    private func start(at segment: PCMBuffer.Segment) -> StartStep {
        guard shared.videoAllowsStart(generation), let start = shared.startTime(of: generation) else { return .waiting }
        // Trim samples before the start so audio and the first video frame begin together.
        let early = Int(pcm.format.frames(forNanoseconds: start - segment.media))
        if early > 0 {
            pcm.skip(frames: min(early, segment.frames))
            return .trimmed
        }
        started = true
        shared.audioStarted.set(generation)
        return .started
    }

    /// Volume and loudness on PCM, muting only on passthrough bursts. Returns `false` if the frames are silent.
    @inline(__always)
    private func applyOutputGain(to buffer: UnsafeMutablePointer<Float>, filled: Int, frameCount: Int, wasStarted: Bool) -> Bool {
        let channels = pcm.format.channelCount
        if passthrough {
            return muteBursts(buffer, frames: filled, channels: channels)
        }
        return applyGain(shared.volume * loudnessLevel(frames: frameCount, wasStarted: wasStarted), to: buffer, frames: filled, channels: channels)
    }

    /// A forward frame step moved the clock while paused (docs/architecture/engine.md#frame-stepping): audio starts again there,
    /// trimmed as at the generation's start, and re-anchors the clock exactly.
    @inline(__always)
    private func followResumePoint() {
        let resume = shared.resumePoint.load()
        guard resume != resumePoint else { return }
        resumePoint = resume
        guard resume.generation == generation else { return }
        started = false
        expectedSampleTime = nil
        if resampling { follower?.flush() }
    }

    /// The loudness gain for the end of this buffer: 1 unless normalizing; follows a lower target at once and a higher one
    /// at `riseDecibelsPerSecond`, so a gain measured from little audio does not swell the sound.
    @inline(__always)
    private func loudnessLevel(frames: Int, wasStarted: Bool) -> Float {
        let normalizing = shared.isNormalizing
        guard normalizing || level != 1 else { return 1 }
        let target = normalizing ? shared.loudnessGain : 1
        // A generation's audio starts after silence, so the gain may jump there.
        if (started && !wasStarted) || target <= level {
            level = target
        } else {
            level = min(target, level * exp(riseRate * Float(frames)))
        }
        return level
    }

    /// Any gain would corrupt the bursts, so the receiver applies the volume; at volume 0 they become silence, which
    /// the receiver plays as such. Returns `false` if the frames are silent.
    @inline(__always)
    private func muteBursts(_ buffer: UnsafeMutablePointer<Float>, frames: Int, channels: Int) -> Bool {
        guard frames > 0 else { return false }
        guard shared.volume == 0 else { return true }
        vDSP_vclr(buffer, 1, vDSP_Length(frames * channels))
        return false
    }

    /// Scales the first `frames` frames by `target`. A change ramps across the buffer so it does not click.
    /// - Returns: `false` if they are silent.
    @inline(__always)
    private func applyGain(_ target: Float, to buffer: UnsafeMutablePointer<Float>, frames: Int, channels: Int) -> Bool {
        let from = gain
        gain = target
        guard frames > 0 else { return false }
        let count = vDSP_Length(frames * channels)
        if from == target {
            if target == 1 { return true }
            if target == 0 {
                vDSP_vclr(buffer, 1, count)
                return false
            }
            var scale = target
            vDSP_vsmul(buffer, 1, &scale, buffer, 1, count)
            return true
        }
        var step = (target - from) / Float(frames)
        for channel in 0..<channels {
            var start = from
            vDSP_vrampmul(buffer + channel, channels, &start, &step, buffer + channel, channels, vDSP_Length(frames))
        }
        return true
    }

    // swiftlint:disable:next function_parameter_count - The pull's results, passed in registers.
    private func updateClock(
        filled: Int,
        frameCount: Int,
        firstMedia: Int64,
        reachedEnd: Bool,
        timestamp: AudioTimestamp,
        since version: ClockVersion
    ) {
        // After the last sample the clock keeps running on host time (docs/architecture/engine.md#clock-and-av-sync).
        let underran = filled < frameCount && !reachedEnd
        if underran {
            // Hold media time where real audio stops; the next samples re-anchor from there.
            let silenceStart = timestamp.presentationTime.advanced(by: pcm.format.nanoseconds(forFrames: Int64(filled)))
            let media = filled > 0 ? firstMedia + pcm.format.nanoseconds(forFrames: Int64(filled)) : nil
            sync.audioStopped(at: silenceStart, media: media, generation: generation, since: version)
            // Samples since the last underrun end it.
            if filled > 0 || !underrun { shared.statistics.audioUnderruns.wrappingAdd(1, ordering: .relaxed) }
            underrun = true
        } else if filled > 0 {
            let discontinuity = expectedSampleTime != timestamp.sampleTime
            // Samples pulled now cannot be heard earlier. Guards against an output whose host time stood still while it
            // was stopped (`AVAudioEngine.pause()`), which would jump media time ahead by the stopped duration.
            let heardAt = max(timestamp.presentationTime, clock.hostClock.now())
            sync.audioHeard(firstMedia, at: heardAt, generation: generation, resync: discontinuity || underrun, since: version)
            underrun = false
        } else if reachedEnd {
            // Every pull after the end, so a write that failed is tried again.
            sync.audioEnded(since: version)
        }
    }
}

// MARK: display-resample

extension AudioRenderer {
    /// `render` through the resampler: directly while the display only has a cadence, at the clock's speed while it
    /// drives the clock (docs/architecture/engine.md#clock-and-av-sync). A fault counts in `displaySyncFaults` before the
    /// clock write it makes, so the Render thread does not take that write for its own.
    // swiftlint:disable:next function_body_length function_parameter_count - One callback's steps in order, passed in registers.
    private func renderFollowing(
        into buffer: UnsafeMutablePointer<Float>,
        frameCount: Int,
        timestamp: AudioTimestamp,
        lock: DisplayLock,
        follower: DisplayFollower,
        wasStarted: Bool,
        armed: Bool,
        since version: ClockVersion
    ) -> Bool {
        follower.activate()
        resampling = true
        let resampler = follower.resampler
        let start = resampler.position
        let discontinuity = expectedSampleTime != timestamp.sampleTime
        let drained = shared.audioDrained.isSet(for: generation)
        let locked = lock.isLocked && lock.generation == generation && lock.serial != follower.leftSerial
        let anchor = clock.anchor()
        var ratio: Double?
        var faulted = false
        // Only once audio plays: before the start trim or while paused a pull is empty, which would read as a fault.
        // `canEnter` and a running clock imply it today; kept so that never depends on them.
        if wasStarted, armed, locked, !drained, follower.canEnter, anchor.isRunning {
            let heardAt = max(timestamp.presentationTime, clock.hostClock.now())
            let heard = follower.segments.media(at: start)
            let error = heard.map { $0 - anchor.media(at: heardAt) } ?? Int64.max
            if discontinuity || error.magnitude > UInt64(DisplayFollower.maximumError) {
                faulted = true
            } else {
                switch follower.follow(speed: anchor.rate / shared.rate, error: error, frames: frameCount) {
                case .follow(let followed):
                    ratio = followed
                    // Fresh for the Render thread's next lock, as when steering.
                    shared.publishAudioClockError(error, generation: generation)
                case .outOfBand:
                    follower.stopFollowing()
                case .driftLimit:
                    shared.displaySyncDriftLimits.wrappingAdd(1, ordering: .releasing)
                    follower.leftSerial = lock.serial
                    follower.stopFollowing()
                }
            }
        } else if follower.isFollowing {
            follower.stopFollowing()
        }
        if faulted { resampler.fault() }

        var pulled = Pull()
        var filled = 0
        if armed {
            let rendered = resampler.render(into: buffer, frameCount: frameCount, ratio: ratio) { destination, count in
                let pull = self.pullSamples(into: destination, frameCount: count, armed: true, recording: true)
                follower.didPull(pull.filled)
                pulled.filled += pull.filled
                pulled.reachedEnd = pulled.reachedEnd || pull.reachedEnd
                return pull.filled
            }
            filled = rendered.filled
            // A short pull while resampling; the end of the audio is not the display's fault.
            if ratio != nil, rendered.faulted, !pulled.reachedEnd { faulted = true }
        } else {
            // Paused: silence, as direct; the resampler's state stays valid, as the source continues.
            pulled = pullSamples(into: buffer, frameCount: frameCount, armed: false)
            buffer.update(repeating: 0, count: frameCount * pcm.format.channelCount)
        }
        if faulted {
            shared.displaySyncFaults.wrappingAdd(1, ordering: .releasing)
            follower.leftSerial = lock.serial
            follower.stopFollowing()
        }
        shared.statistics.audioSpeedBits.store((ratio ?? 1).bitPattern, ordering: .relaxed)
        let audible = applyOutputGain(to: buffer, filled: filled, frameCount: frameCount, wasStarted: wasStarted)

        if pulled.reachedEnd {
            shared.audioDrained.set(generation)
        }
        // Ended while locked, the display runs the clock on and puts the rate back when it unlocks.
        let displayKeepsClock = locked && !faulted && (drained || pulled.reachedEnd) && sync.isDisplayDriven(generation)
        if started, armed, ratio == nil || faulted, !displayKeepsClock {
            let end = resampler.position
            updateClockFromPositions(
                filled: filled, frameCount: frameCount, heard: follower.segments.media(at: start), stopped: follower.segments.media(at: end),
                speed: filled > 0 ? (end - start) / Double(filled) : 1, reachedEnd: pulled.reachedEnd, timestamp: timestamp, since: version
            )
        }
        expectedSampleTime = timestamp.sampleTime + Int64(frameCount)
        if !lock.isArmed || lock.generation != generation {
            follower.deactivate()
            resampling = follower.isActive
        }
        return audible
    }

    /// `updateClock` with media from the resampler's positions: `heard` at the first frame output, `stopped` after the
    /// last one from the source; `speed` is the source frames per output frame played.
    // swiftlint:disable:next function_parameter_count - The render's results, passed in registers.
    private func updateClockFromPositions(
        filled: Int,
        frameCount: Int,
        heard: Int64?,
        stopped: Int64?,
        speed: Double,
        reachedEnd: Bool,
        timestamp: AudioTimestamp,
        since version: ClockVersion
    ) {
        let underran = filled < frameCount && !reachedEnd
        if underran {
            let silenceStart = timestamp.presentationTime.advanced(by: pcm.format.nanoseconds(forFrames: Int64(filled)))
            sync.audioStopped(at: silenceStart, media: filled > 0 ? stopped : nil, generation: generation, since: version)
            if filled > 0 || !underrun { shared.statistics.audioUnderruns.wrappingAdd(1, ordering: .relaxed) }
            underrun = true
        } else if filled > 0, let heard {
            let discontinuity = expectedSampleTime != timestamp.sampleTime
            let heardAt = max(timestamp.presentationTime, clock.hostClock.now())
            // The Render thread locks only while this error is small.
            shared.publishAudioClockError(heard - clock.media(at: heardAt), generation: generation)
            sync.audioHeard(heard, at: heardAt, speed: speed, generation: generation, resync: discontinuity || underrun, since: version)
            underrun = false
        } else if reachedEnd {
            sync.audioEnded(since: version)
        }
    }
}

/// The core's `AudioRenderSource`: forwards pulls to the renderer of the output's current format.
// @unchecked: `renderer` and `channelCount` change only through `install`, which takes proof that the output does not
// pull; `start()` orders them before the next pull.
final class AudioSourceProxy: AudioRenderSource, @unchecked Sendable {
    /// Keeps `renderer` alive; released only by `install`, on the control plane.
    private var owner: AudioRenderer?
    /// Read on the Audio render thread without retaining it, so a pull never releases it.
    private unowned(unsafe) var renderer: AudioRenderer?
    private var channelCount = 1
    private let onFormatChange: @Sendable () -> Void

    init(onFormatChange: @escaping @Sendable () -> Void) {
        self.onFormatChange = onFormatChange
    }

    /// Control plane. Pulls from `renderer` from the next `start()` on.
    func install(_ renderer: AudioRenderer, channelCount: Int, _ stopped: OutputStopped) {
        owner = renderer
        self.renderer = renderer
        self.channelCount = channelCount
        renderer.publishPassthrough()
    }

    func render(into buffer: UnsafeMutablePointer<Float>, frameCount: Int, timestamp: AudioTimestamp) -> Bool {
        if let renderer { return renderer.render(into: buffer, frameCount: frameCount, timestamp: timestamp) }
        buffer.update(repeating: 0, count: frameCount * channelCount)
        return false
    }

    func outputFormatDidChange() { onFormatChange() }
}
