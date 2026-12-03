import Benchmark
@_spi(Benchmark) import FlowEngine
import FlowModuleAPI

func pcmBufferBenchmarks() {
    // One AAC packet (1024 stereo frames at 48 kHz) from the Audio decode thread, then two 512-frame callbacks taking it on
    // the Audio render thread. Timestamps follow on, so no new run (mark) starts.
    Benchmark("PCMBuffer.writeRead", configuration: hotPathConfiguration(.kilo)) { benchmark in
        let format = PCMFormat(sampleRate: 48_000, channelCount: 2)
        let pcm = PCMBuffer(format: format, capacityFrames: 4096, lowWaterFrames: 0)
        let input = UnsafeMutableBufferPointer<Float>.allocate(capacity: 1024 * 2)
        let output = UnsafeMutablePointer<Float>.allocate(capacity: 512 * 2)
        input.initialize(repeating: 0.5)
        output.initialize(repeating: 0, count: 512 * 2)
        defer {
            input.deallocate()
            output.deallocate()
        }
        let packetDuration = format.nanoseconds(forFrames: 1024)
        func packet(_ index: Int) {
            pcm.write(UnsafeBufferPointer(input), media: Int64(index) * packetDuration, generation: 1)
            for _ in 0..<2 {
                blackHole(pcm.segment())
                pcm.read(into: output, frames: 512)
            }
        }
        // The first write starts the generation's run.
        packet(0)
        benchmark.measure(keeping: pcm) {
            for index in benchmark.scaledIterations {
                packet(index + 1)
            }
        }
    }
}
