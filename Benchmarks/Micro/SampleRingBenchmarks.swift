import Benchmark
@_spi(Benchmark) import FlowEngine

func sampleRingBenchmarks() {
    // One 10 ms stereo buffer at 48 kHz through the PCM ring.
    Benchmark("SampleRing.writeRead", configuration: hotPathConfiguration(.kilo)) { benchmark in
        let ring = SampleRing(capacity: 4096)
        let input = UnsafeMutableBufferPointer<Float>.allocate(capacity: 960)
        let output = UnsafeMutableBufferPointer<Float>.allocate(capacity: 960)
        input.initialize(repeating: 0.5)
        output.initialize(repeating: 0)
        defer {
            input.deallocate()
            output.deallocate()
        }
        benchmark.measure(keeping: ring) {
            for _ in benchmark.scaledIterations {
                blackHole(ring.write(UnsafeBufferPointer(input)))
                blackHole(ring.read(into: output))
            }
        }
    }
}
