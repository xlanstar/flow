import Benchmark
@_spi(Benchmark) import FlowEngine
import FlowMedia
import FlowModuleAPI
import Synchronization

func audioRendererBenchmarks() {
    // Audio render thread per callback at unity gain; the clock stays in its dead band.
    Benchmark("AudioRenderer.render.steady", configuration: hotPathConfiguration(.kilo)) { benchmark in
        let fixture = AudioRenderFixture(callbacks: benchmark.scaledIterations.count)
        benchmark.measure(keeping: fixture) {
            for index in benchmark.scaledIterations {
                blackHole(fixture.render(index + 1))
            }
        }
    }

    // The volume changes every callback, so each one ramps the gain of every channel.
    Benchmark("AudioRenderer.render.ramp", configuration: hotPathConfiguration(.kilo)) { benchmark in
        let fixture = AudioRenderFixture(callbacks: benchmark.scaledIterations.count)
        benchmark.measure(keeping: fixture) {
            for index in benchmark.scaledIterations {
                fixture.shared.volumeBits.store(Float(index.isMultiple(of: 2) ? 0.5 : 1).bitPattern, ordering: .relaxed)
                blackHole(fixture.render(index + 1))
            }
        }
    }

    // The PCM ring ran dry (decoding fell behind): every callback outputs silence and leaves the clock held where the
    // audio stopped.
    Benchmark("AudioRenderer.render.underrun", configuration: hotPathConfiguration(.kilo)) { benchmark in
        let fixture = AudioRenderFixture(callbacks: 0)
        benchmark.measure(keeping: fixture) {
            for index in benchmark.scaledIterations {
                blackHole(fixture.render(index + 1))
            }
        }
    }

    // display-resample: audio follows the clock the display drives, through the resampler; the clock's speed changes
    // every callback (one clock write each), so the ratio does, as drift correction makes it.
    Benchmark("AudioRenderer.render.resampled", configuration: hotPathConfiguration(.kilo)) { benchmark in
        let fixture = AudioRenderFixture(callbacks: benchmark.scaledIterations.count, following: true)
        benchmark.measure(keeping: fixture) {
            for index in benchmark.scaledIterations {
                blackHole(fixture.render(index + 1, clockSpeed: index.isMultiple(of: 2) ? 1.001 : 1.0009))
            }
        }
    }

    // Normalizing, with the loudness gain rising every callback (an `exp` per buffer) and falling every other.
    Benchmark("AudioRenderer.render.normalized", configuration: hotPathConfiguration(.kilo)) { benchmark in
        let fixture = AudioRenderFixture(callbacks: benchmark.scaledIterations.count)
        fixture.shared.normalizing.store(true, ordering: .relaxed)
        benchmark.measure(keeping: fixture) {
            for index in benchmark.scaledIterations {
                fixture.shared.loudnessGainBits.store(Float(index.isMultiple(of: 2) ? 0.5 : 2).bitPattern, ordering: .relaxed)
                blackHole(fixture.render(index + 1))
            }
        }
    }
}

/// An armed renderer pulling 512 stereo frames at 48 kHz per callback, as `AVAudioEngine` does.
///
/// The PCM ring holds the samples of `callbacks` callbacks after callback 0 before measuring, so only the Audio render
/// thread is measured. Callback 0 runs in `init`: it starts audio and anchors the clock, which happens once per generation.
/// `following`: the display has locked generation 1 and runs the clock 0.1% fast, as for 23.976p on 120 Hz.
private final class AudioRenderFixture {
    static let format = PCMFormat(sampleRate: 48_000, channelCount: 2)
    static let frameCount = 512

    let shared = PlaybackAtomics(statistics: PlaybackStatistics())
    private let host = ManualHostClock()
    private let renderer: AudioRenderer
    private let clock: PlaybackClock
    private let output: UnsafeMutablePointer<Float>

    init(callbacks: Int, following: Bool = false) {
        let channels = Self.format.channelCount
        // Following plays up to 0.12% more source frames, and pulls the look-ahead.
        let frames = (callbacks + 1) * Self.frameCount * (following ? 1002 : 1000) / 1000 + 64
        let pcm = PCMBuffer(format: Self.format, capacityFrames: frames + 1, lowWaterFrames: 0)
        let samples = UnsafeMutableBufferPointer<Float>.allocate(capacity: frames * channels)
        samples.initialize(repeating: 0.25)
        pcm.write(UnsafeBufferPointer(samples), media: 0, generation: 1)
        samples.deallocate()
        output = .allocate(capacity: Self.frameCount * channels)
        output.initialize(repeating: 0, count: Self.frameCount * channels)
        shared.playing.store(true, ordering: .relaxed)
        clock = PlaybackClock(hostClock: host)
        renderer = AudioRenderer(pcm: pcm, shared: shared, sync: SyncController(clock: clock, shared: shared))
        if following { shared.publishDisplayLock(DisplayLock(generation: 1, serial: 1, isArmed: true, isLocked: true)) }
        _ = render(0)
    }

    deinit {
        output.deallocate()
    }

    /// `render`, after the display sets the clock's rate to `clockSpeed`.
    func render(_ index: Int, clockSpeed: Double) -> Bool {
        let time = HostTime(nanoseconds: UInt64(Self.format.nanoseconds(forFrames: Int64(index * Self.frameCount))))
        let anchor = clock.anchor()
        clock.set(ClockAnchor(hostTime: time, media: anchor.media(at: time), rate: clockSpeed))
        return render(index)
    }

    /// Callback `index`, heard when the previous one ends.
    func render(_ index: Int) -> Bool {
        let sampleTime = Int64(index * Self.frameCount)
        let time = HostTime(nanoseconds: UInt64(Self.format.nanoseconds(forFrames: sampleTime)))
        host.set(time)
        let timestamp = AudioTimestamp(hostTime: time, sampleTime: sampleTime, latency: 0)
        return renderer.render(into: output, frameCount: Self.frameCount, timestamp: timestamp)
    }
}
