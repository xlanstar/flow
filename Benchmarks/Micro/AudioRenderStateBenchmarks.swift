import AudioToolbox
import AVFAudio
import Benchmark
@_spi(Benchmark) import FlowAVAudio
import FlowMedia
import FlowModuleAPI

func audioRenderStateBenchmarks() {
    // Audio render thread per IO cycle, as the source node's render block of `AVAudioEngineOutput` runs it: at rate 1,
    // pulling the core's source straight into the 1024-frame stereo buffer.
    audioRenderBenchmark("AudioRenderState.render.direct", rate: 1, scale: .kilo)
    // At 1.5×: the block pulls through `AUNewTimePitch`, which pulls the source through its input callback.
    audioRenderBenchmark("AudioRenderState.render.stretched", rate: 1.5, scale: .one)
}

/// The render state on a stub source, once per IO cycle; `AUNewTimePitch` is Apple's, the rest is Flow's.
private func audioRenderBenchmark(_ name: String, rate: Double, scale: BenchmarkScalingFactor) {
    Benchmark(name, configuration: hotPathConfiguration(scale)) { benchmark in
        guard let fixture = AudioRenderFixture(rate: rate) else { return benchmark.error("no render slot or time-stretch unit") }
        // Enters time-stretch and lets the unit settle, as when the rate changes during playback.
        for _ in 0..<16 {
            fixture.render()
        }
        benchmark.measure(keeping: fixture) {
            for _ in benchmark.scaledIterations {
                blackHole(fixture.render())
            }
        }
    }
}

private final class AudioRenderFixture {
    static let format = PCMFormat(sampleRate: 48_000, channelCount: 2)
    /// `AVAudioEngineOutput.ioBufferFrames`.
    static let frames: AVAudioFrameCount = 1024

    private let detached: DetachedAudioRender
    private let buffers: UnsafeMutableAudioBufferListPointer
    private let samples: UnsafeMutablePointer<Float>
    private var silence: ObjCBool = false
    private var timestamp = AudioTimeStamp()

    init?(rate: Double) {
        guard let render = DetachedAudioRender(source: StubSource(), format: Self.format) else { return nil }
        render.setRate(rate)
        detached = render
        let count = Int(Self.frames) * Self.format.channelCount
        samples = .allocate(capacity: count)
        samples.initialize(repeating: 0, count: count)
        buffers = AudioBufferList.allocate(maximumBuffers: 1)
        buffers[0] = AudioBuffer(
            mNumberChannels: UInt32(Self.format.channelCount), mDataByteSize: UInt32(count * MemoryLayout<Float>.size), mData: samples
        )
        timestamp.mFlags = [.sampleTimeValid, .hostTimeValid]
    }

    deinit {
        samples.deallocate()
        free(buffers.unsafeMutablePointer)
    }

    /// One IO cycle, continuing the last one.
    @discardableResult
    func render() -> OSStatus {
        timestamp.mHostTime = mach_absolute_time()
        let status = detached.render(silence: &silence, timestamp: &timestamp, frameCount: Self.frames, output: buffers.unsafeMutablePointer)
        timestamp.mSampleTime += Double(Self.frames)
        return status
    }
}

/// Stands in for the core's `AudioRenderSource`, which `AudioRenderer.render.*` measures.
private final class StubSource: AudioRenderSource, @unchecked Sendable {
    func render(into buffer: UnsafeMutablePointer<Float>, frameCount: Int, timestamp: AudioTimestamp) -> Bool {
        blackHole(timestamp.sampleTime)
        return true
    }

    func outputFormatDidChange() {}
}
