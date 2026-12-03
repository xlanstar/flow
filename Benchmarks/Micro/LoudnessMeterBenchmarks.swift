import Benchmark
@_spi(Benchmark) import FlowEngine
import FlowModuleAPI
import Foundation

func loudnessMeterBenchmarks() {
    // Audio decode thread with `audio.normalize` on: one AAC packet (1024 stereo frames at 48 kHz) through the
    // K-weighting, completing a block about every fifth packet.
    Benchmark("LoudnessMeter.measure", configuration: hotPathConfiguration(.one)) { benchmark in
        let meter = LoudnessMeter(format: PCMFormat(sampleRate: 48_000, channelCount: 2), history: LoudnessHistory())
        let input = UnsafeMutableBufferPointer<Float>.allocate(capacity: 1024 * 2)
        for index in input.indices {
            input[index] = Float(sin(Double(index / 2) * 0.13) * 0.3)
        }
        defer { input.deallocate() }
        benchmark.measure(keeping: meter) {
            for _ in benchmark.scaledIterations where meter.measure(UnsafeBufferPointer(input)) {
                blackHole(meter.gain)
            }
        }
    }
}
