import Benchmark
import FlowTestSupport

// Frame Graph: a frame's `next()` through one passthrough segment, its frames ready upstream; the await chain each
// segment adds per frame. A test mock, not shipped code, so its instructions are reported only.
func mockFrameSegmentBenchmarks() {
    Benchmark("MockFrameSegment.next", configuration: hotPathConfiguration(.kilo, instructionsPercent: nil)) { benchmark async throws in
        let root = try MockRootSource(count: benchmark.scaledIterations.count + 1)
        let segment = try MockFrameSegment(input: root, maxHeldFrames: 1)
        // Each sample runs in a new task, whose allocator mallocs a slab for the first call's async frames.
        _ = try await segment.next()
        benchmark.startMeasurement()
        for _ in benchmark.scaledIterations {
            try await blackHole(segment.next())
        }
        benchmark.stopMeasurement()
        // Its frames' buffers would be released while measuring, which allocates.
        withExtendedLifetime(segment) {}
    }
}
