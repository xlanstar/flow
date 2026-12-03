import FlowDiagnostics
import Testing

// Counters are process-global; serialize so deltas are not polluted by sibling tests.
@Suite(.serialized)
struct FlowMetricsTests {
    @Test(arguments: FlowMetrics.Counter.allCases)
    func incrementShowsInSnapshotDelta(counter: FlowMetrics.Counter) {
        let before = FlowMetrics.snapshot()
        FlowMetrics.increment(counter)
        FlowMetrics.increment(counter, by: 2)
        let delta = FlowMetrics.snapshot() - before

        var expected = CounterSnapshot.zero
        if FlowMetrics.isEnabled {
            expected[counter] = 3
        }
        #expect(delta == expected)
    }

    @Test func resetZeroesAllCounters() {
        for counter in FlowMetrics.Counter.allCases {
            FlowMetrics.increment(counter)
        }
        FlowMetrics.reset()
        #expect(FlowMetrics.snapshot().isZero)
    }

    @Test func concurrentIncrementsAreNotLost() async {
        let before = FlowMetrics.snapshot()
        await withTaskGroup { group in
            for _ in 0..<8 {
                group.addTask {
                    for _ in 0..<10_000 {
                        FlowMetrics.increment(.poolMiss)
                    }
                }
            }
        }
        let delta = FlowMetrics.snapshot() - before
        #expect(delta.poolMiss == (FlowMetrics.isEnabled ? 80_000 : 0))
    }

    #if Metrics
    @Test func traitEnablesCounters() {
        #expect(FlowMetrics.isEnabled)
    }
    #else
    @Test func countersCompileToNoOpsWithoutTrait() {
        #expect(!FlowMetrics.isEnabled)
        FlowMetrics.increment(.gpuCopy, by: 5)
        #expect(FlowMetrics.snapshot().isZero)
    }
    #endif

    @Test func snapshotSubtractionWrapsAfterReset() {
        let later = CounterSnapshot(cpuPixelAccess: 1, gpuCopy: 0, surfaceAlloc: 0, poolMiss: 0, commandBufferSubmit: 0)
        let earlier = CounterSnapshot(cpuPixelAccess: 2, gpuCopy: 0, surfaceAlloc: 0, poolMiss: 0, commandBufferSubmit: 0)
        #expect((later - earlier).cpuPixelAccess == .max)
    }
}
