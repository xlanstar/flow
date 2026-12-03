import Accelerate
import FlowMedia
public import FlowModuleAPI
import Synchronization

/// Behind the core's `AudioRenderSource`: plays the PCM ring at `PlaybackAtomics.volume` times the loudness gain
/// (docs/architecture/audio.md#響度正規化) and reports what is heard to the `SyncController`, whose audio driver runs the
/// clock (docs/architecture/engine.md#時鐘與-av-同步). Passthrough bursts play unaltered, or as silence while muted
/// (docs/architecture/audio.md#passthrough).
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

    /// Fastest rise of the loudness gain; falls apply within a buffer, like volume.
    static let riseDecibelsPerSecond = 3.0

    public init(pcm: PCMBuffer, shared: PlaybackAtomics, sync: SyncController) {
        self.pcm = pcm
        self.shared = shared
        self.sync = sync
        clock = sync.clock
        riseRate = Float(log(10) / 20 * Self.riseDecibelsPerSecond / Double(pcm.format.sampleRate))
        passthrough = pcm.format.passthrough != nil
    }

    // swiftlint:disable:next cyclomatic_complexity - Pre-existing debt; split before adding branches.
    public func render(into buffer: UnsafeMutablePointer<Float>, frameCount: Int, timestamp: AudioTimestamp) -> Bool {
        let channels = pcm.format.channelCount
        // Before the state it decides from, so a pause or seek after it makes the clock write fail.
        let version = clock.currentVersion
        let current = shared.currentGeneration
        if current != generation {
            generation = current
            started = false
            underrun = false
        }
        followResumePoint()
        let wasStarted = started
        let armed = shared.isPlaying

        var filled = 0
        var firstMedia: Int64 = 0
        var reachedEnd = false
        while filled < frameCount {
            guard let segment = pcm.segment() else { break }
            if segment.generation != generation {
                // Older runs are skipped; a stale end mark means the new generation has not arrived yet.
                guard segment.generation.isOlder(than: generation), !segment.isEnd, segment.frames > 0 else { break }
                pcm.skip(frames: segment.frames)
                continue
            }
            if segment.isEnd {
                reachedEnd = true
                break
            }
            guard segment.frames > 0, armed else { break }
            if !started {
                guard shared.videoAllowsStart(generation), let start = shared.startTime(of: generation) else { break }
                // Trim samples before the start so audio and the first video frame begin together.
                let early = Int(pcm.format.frames(forNanoseconds: start - segment.media))
                if early > 0 {
                    pcm.skip(frames: min(early, segment.frames))
                    continue
                }
                started = true
                shared.audioStarted.set(generation)
            }
            let count = min(segment.frames, frameCount - filled)
            if filled == 0 { firstMedia = segment.media }
            pcm.read(into: buffer + filled * channels, frames: count)
            filled += count
        }
        if filled < frameCount {
            (buffer + filled * channels).update(repeating: 0, count: (frameCount - filled) * channels)
        }
        let audible = if passthrough {
            muteBursts(buffer, frames: filled, channels: channels)
        } else {
            applyGain(shared.volume * loudnessLevel(frames: frameCount, wasStarted: wasStarted), to: buffer, frames: filled, channels: channels)
        }

        if reachedEnd {
            shared.audioDrained.set(generation)
        }
        if started, armed {
            updateClock(filled: filled, frameCount: frameCount, firstMedia: firstMedia, reachedEnd: reachedEnd, timestamp: timestamp, since: version)
        }
        expectedSampleTime = timestamp.sampleTime + Int64(frameCount)
        return audible
    }

    /// A forward frame step moved the clock while paused (docs/architecture/engine.md#逐幀): audio starts again there,
    /// trimmed as at the generation's start, and re-anchors the clock exactly.
    @inline(__always)
    private func followResumePoint() {
        let resume = shared.resumePoint.load()
        guard resume != resumePoint else { return }
        resumePoint = resume
        guard resume.generation == generation else { return }
        started = false
        expectedSampleTime = nil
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
        // After the last sample the clock keeps running on host time (docs/architecture/engine.md#時鐘與-av-同步).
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
    }

    func render(into buffer: UnsafeMutablePointer<Float>, frameCount: Int, timestamp: AudioTimestamp) -> Bool {
        if let renderer { return renderer.render(into: buffer, frameCount: frameCount, timestamp: timestamp) }
        buffer.update(repeating: 0, count: frameCount * channelCount)
        return false
    }

    func outputFormatDidChange() { onFormatChange() }
}
