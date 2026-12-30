import Benchmark
import FlowTestSupport

// Frame Graph: a frame's `next()` through one passthrough segment, its frames ready upstream; the await chain each
// segment adds per frame. A test mock, not shipped code, so its instructions are reported only.
func mockFrameSegmentBenchmarks() {
    Benchmark("MockFrameSegment.next", configuration: hotPathConfiguration(.kilo, instructionsPercent: nil)) { benchmark async throws in
        let root = try MockRootSource(count: benchmark.scaledIterations.count)
        let segment = try MockFrameSegment(input: root, maxHeldFrames: 1)
        benchmark.startMeasurement()
        for _ in benchmark.scaledIterations {
            try await blackHole(segment.next())
        }
        benchmark.stopMeasurement()
        // Its frames' buffers would be released while measuring, which allocates.
        withExtendedLifetime(segment) {}
    }
}
