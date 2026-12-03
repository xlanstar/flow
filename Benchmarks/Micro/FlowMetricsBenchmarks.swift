import Benchmark
import FlowDiagnostics

func flowMetricsBenchmarks() {
    // Counters run on real-time threads: any allocation is a regression.
    Benchmark("FlowMetrics.increment", configuration: hotPathConfiguration(.mega)) { benchmark in
        precondition(FlowMetrics.isEnabled, "Benchmarks must depend on Core with the Metrics trait")
        for _ in benchmark.scaledIterations {
            FlowMetrics.increment(.gpuCopy)
        }
    }
}
