@_spi(Benchmark) @testable import FlowEngine
import FlowMedia
import FlowModuleAPI
import FlowTestSupport
import Foundation
import Synchronization
import Testing

/// Volume is applied on the Audio render thread, after the PCM ring.
struct AudioRendererGainTests {
    static let frames = 64
    let shared = PlaybackAtomics(statistics: PlaybackStatistics())
    let renderer: AudioRenderer

    init(passthrough: CodecID? = nil) {
        let format = PCMFormat(sampleRate: 48_000, channelCount: 2, passthrough: passthrough)
        let pcm = PCMBuffer(format: format, capacityFrames: 1024, lowWaterFrames: 0, producerWakeup: Wakeup())
        // Distinct channels, to catch a ramp that crosses them.
        let samples = (0..<(512 * 2)).map { $0.isMultiple(of: 2) ? Float(0.5) : -0.25 }
        _ = samples.withUnsafeBufferPointer { pcm.write($0, media: 0, generation: 1) }
        shared.setTracks(video: false, audio: true)
        shared.playing.store(true, ordering: .relaxed)
        renderer = AudioRenderer(pcm: pcm, shared: shared, sync: SyncController(clock: PlaybackClock(hostClock: ManualHostClock()), shared: shared))
    }

    func setVolume(_ volume: Float) {
        shared.volumeBits.store(volume.bitPattern, ordering: .relaxed)
    }

    /// Renders one buffer; returns its samples and whether the renderer called it audible.
    func render(pull: Int) -> (samples: [Float], audible: Bool) {
        var samples = [Float](repeating: .nan, count: Self.frames * 2)
        let audible = samples.withUnsafeMutableBufferPointer { buffer in
            renderer.render(
                into: buffer.baseAddress!, // swiftlint:disable:this force_unwrapping - Non-empty array.
                frameCount: Self.frames,
                timestamp: AudioTimestamp(hostTime: HostTime(nanoseconds: 1_000_000_000), sampleTime: Int64(pull * Self.frames), latency: 0)
            )
        }
        return (samples, audible)
    }

    @Test func unityGainLeavesSamplesUntouched() {
        let (samples, audible) = render(pull: 0)
        #expect(audible)
        #expect(samples[0] == 0.5 && samples[1] == -0.25)
        #expect(samples[Self.frames * 2 - 2] == 0.5 && samples[Self.frames * 2 - 1] == -0.25)
    }

    @Test func volumeChangeRampsAcrossOneBuffer() {
        _ = render(pull: 0)
        setVolume(0.5)
        let (ramp, _) = render(pull: 1)
        let left = stride(from: 0, to: ramp.count, by: 2).map { ramp[$0] }
        let right = stride(from: 1, to: ramp.count, by: 2).map { ramp[$0] }
        #expect(left.first == 0.5, "Starts at the previous gain")
        #expect(zip(left, left.dropFirst()).allSatisfy { $0 > $1 })
        #expect(zip(left, right).allSatisfy { abs($0 * -0.5 - $1) < 1e-6 }, "Both channels follow the same ramp")
        #expect(abs(left[left.count - 1] - 0.25) < 0.01)

        let (steady, audible) = render(pull: 2)
        #expect(audible)
        #expect(steady == Array(repeating: [0.25, -0.125], count: Self.frames).flatMap(\.self))
    }

    @Test func mutedOutputIsSilent() {
        setVolume(0)
        let (ramp, rampAudible) = render(pull: 0)
        #expect(rampAudible, "The ramp down is still audible")
        #expect(ramp[0] == 0.5)
        let (muted, audible) = render(pull: 1)
        #expect(!audible)
        #expect(muted.allSatisfy { $0 == 0 })
    }
}

/// docs/architecture/audio.md#passthrough: any gain would corrupt the bursts, so they play unaltered, or as silence at
/// volume 0; normalization does not apply.
struct AudioRendererPassthroughTests {
    let gain = AudioRendererGainTests(passthrough: .ac3)

    @Test func volumeAndLoudnessLeaveBurstsUntouched() {
        gain.setVolume(0.5)
        gain.shared.normalizing.store(true, ordering: .relaxed)
        gain.shared.loudnessGainBits.store(Float(0.25).bitPattern, ordering: .relaxed)
        for pull in 0..<2 {
            let (samples, audible) = gain.render(pull: pull)
            #expect(audible)
            #expect(samples == Array(repeating: [0.5, -0.25], count: AudioRendererGainTests.frames).flatMap(\.self))
        }
    }

    @Test func volumeZeroSendsSilence() {
        gain.setVolume(0)
        let (samples, audible) = gain.render(pull: 0)
        #expect(!audible)
        #expect(samples.allSatisfy { $0 == 0 })
    }
}

/// The loudness gain (docs/architecture/audio.md#loudness-normalization) multiplies the volume on the Audio render thread.
struct AudioRendererLoudnessTests {
    let gain = AudioRendererGainTests()

    func normalize(_ on: Bool, gain level: Float) {
        gain.shared.normalizing.store(on, ordering: .relaxed)
        gain.shared.loudnessGainBits.store(level.bitPattern, ordering: .relaxed)
    }

    func left(_ samples: [Float]) -> [Float] { stride(from: 0, to: samples.count, by: 2).map { samples[$0] } }

    @Test func gainIsIgnoredWhileNotNormalizing() {
        normalize(false, gain: 0.5)
        #expect(left(gain.render(pull: 0).samples).allSatisfy { $0 == 0.5 })
    }

    @Test func lowerGainAppliesWithinABufferAndMultipliesVolume() {
        normalize(true, gain: 1)
        _ = gain.render(pull: 0)
        gain.setVolume(0.5)
        normalize(true, gain: 0.5)
        let ramp = left(gain.render(pull: 1).samples)
        #expect(ramp.first == 0.5)
        #expect(abs((ramp.last ?? 0) - 0.125) < 0.01)
        #expect(left(gain.render(pull: 2).samples).allSatisfy { $0 == 0.125 })
    }

    @Test func higherGainRisesAtTheLimitedRate() throws {
        normalize(true, gain: 1)
        _ = gain.render(pull: 0)
        normalize(true, gain: 2)
        let samples = left(gain.render(pull: 1).samples)
        // 3 dB/s over 64 frames at 48 kHz.
        let expected = Float(0.5 * pow(10, 3.0 / 20 * 64 / 48_000))
        #expect(try abs(#require(samples.last) - expected) < 1e-4)
        #expect(samples.allSatisfy { $0 >= 0.5 && $0 <= expected + 1e-6 })
    }

    @Test func firstAudioOfAGenerationTakesTheGainAtOnce() {
        normalize(true, gain: 2)
        _ = gain.render(pull: 0)
        #expect(left(gain.render(pull: 1).samples).allSatisfy { $0 == 1 })
    }
}

/// docs/architecture/engine.md#frame-stepping: a forward frame step moves the clock while paused; audio that played before starts
/// again at the resume point, not where it paused.
struct AudioRendererResumeTests {
    static let frames = 64
    let host = ManualHostClock()
    let shared = PlaybackAtomics(statistics: PlaybackStatistics())
    let sync: SyncController
    let renderer: AudioRenderer
    var pulls = 0

    init() {
        let format = PCMFormat(sampleRate: 48_000, channelCount: 2)
        let pcm = PCMBuffer(format: format, capacityFrames: 8192, lowWaterFrames: 0, producerWakeup: Wakeup())
        // Each frame's samples are its index, so a pull shows where in the media it starts.
        let samples = (0..<4800).flatMap { [Float($0), Float($0)] }
        _ = samples.withUnsafeBufferPointer { pcm.write($0, media: 0, generation: 1) }
        shared.setTracks(video: false, audio: true)
        sync = SyncController(clock: PlaybackClock(hostClock: host), shared: shared)
        sync.hold(at: 0)
        renderer = AudioRenderer(pcm: pcm, shared: shared, sync: sync)
    }

    /// One pull; returns the media frame index of its first sample (0 if silent).
    mutating func pull() -> Float {
        var samples = [Float](repeating: .nan, count: Self.frames * 2)
        samples.withUnsafeMutableBufferPointer { buffer in
            _ = renderer.render(
                into: buffer.baseAddress!, // swiftlint:disable:this force_unwrapping - Non-empty array.
                frameCount: Self.frames,
                timestamp: AudioTimestamp(hostTime: host.now(), sampleTime: Int64(pulls * Self.frames), latency: 0)
            )
        }
        pulls += 1
        host.advance(nanoseconds: Int64(Self.frames) * 1_000_000_000 / 48_000)
        return samples[0]
    }

    @Test mutating func aStepWhilePausedRestartsAudioAtTheResumePoint() {
        sync.play()
        #expect(pull() == 0)
        #expect(pull() == 64)
        sync.pause()
        #expect(pull() == 0, "Silence while paused")

        // 960 frames: 20 ms.
        let resume: Int64 = 20_000_000
        #expect(sync.stepped(to: resume, generation: 1, since: sync.clock.currentVersion))
        #expect(pull() == 0)
        sync.play()
        #expect(pull() == 960, "Trimmed to the resume point, not 128 where it paused")
        #expect(sync.clock.anchor().isRunning)
        #expect(sync.clock.media(at: host.now()) == resume + 1_333_333, "Anchored at it when heard, one pull ago")
        #expect(pull() == 1024)
    }

    @Test mutating func aPauseWithoutAStepResumesWhereTheRingStopped() {
        sync.play()
        _ = pull()
        sync.pause()
        _ = pull()
        sync.play()
        #expect(pull() == 64)
    }
}

/// docs/architecture/engine.md#clock-and-av-sync: once the generation's audio has ended the host driver runs the clock, at
/// the playback rate rather than the last slew.
struct AudioRendererEndTests {
    static let frames = 64
    let host = ManualHostClock()
    let shared = PlaybackAtomics(statistics: PlaybackStatistics())
    let sync: SyncController
    let renderer: AudioRenderer
    var pulls = 0

    init() {
        let format = PCMFormat(sampleRate: 48_000, channelCount: 2)
        let pcm = PCMBuffer(format: format, capacityFrames: 1024, lowWaterFrames: 0, producerWakeup: Wakeup())
        let samples = [Float](repeating: 0.5, count: Self.frames * 2)
        _ = samples.withUnsafeBufferPointer { pcm.write($0, media: 0, generation: 1) }
        _ = pcm.writeEnd(generation: 1)
        shared.setTracks(video: false, audio: true)
        sync = SyncController(clock: PlaybackClock(hostClock: host), shared: shared)
        sync.hold(at: 0)
        renderer = AudioRenderer(pcm: pcm, shared: shared, sync: sync)
    }

    mutating func pull() {
        var samples = [Float](repeating: .nan, count: Self.frames * 2)
        samples.withUnsafeMutableBufferPointer { buffer in
            _ = renderer.render(
                into: buffer.baseAddress!, // swiftlint:disable:this force_unwrapping - Non-empty array.
                frameCount: Self.frames,
                timestamp: AudioTimestamp(hostTime: host.now(), sampleTime: Int64(pulls * Self.frames), latency: 0)
            )
        }
        pulls += 1
    }

    @Test(arguments: [1.0, 1.5])
    mutating func theClockRunsOnAtThePlaybackRateAfterAudioEnds(rate: Double) throws {
        sync.setRate(rate)
        sync.play()
        pull()
        host.advance(milliseconds: 1)
        // Audio heard 10 ms ahead slews the clock.
        sync.audioHeard(sync.clock.media(at: host.now()) + 10_000_000, at: host.now(), generation: 1, resync: false, since: sync.clock.currentVersion)
        try #require(sync.clock.anchor().rate == rate + PlaybackClock.maxSlew * rate)
        host.advance(milliseconds: 1)

        let media = sync.clock.media(at: host.now())
        pull()
        #expect(sync.driver(in: 1) == .host)
        #expect(sync.clock.anchor().rate == rate)
        #expect(sync.clock.media(at: host.now()) == media, "Continuous")
    }
}
