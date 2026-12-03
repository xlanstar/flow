import Benchmark
import BenchmarkSupport
import Foundation
import PlaybackWorkload

// Entry point required by BenchmarkPlugin. Run with `--disable-sandbox`: the plugin sandbox denies IOSurface, VT, and Metal.
let benchmarks: @Sendable () -> Void = {
    Benchmark.setup = {
        try Environment.setUp(audio: true)
        FileHandle.standardError.write(Data(
            "environment: display asleep \(Environment.displayAsleep), screen locked \(Environment.screenLocked)\n".utf8
        ))
    }
    // Built beside this executable (`scripts/bench.sh`).
    let worker = Bundle.main.bundleURL.appending(path: "PlaybackWorker")
    for scenario in Scenario.all {
        Benchmark(
            scenario.name,
            configuration: .init(
                metrics: PlaybackMetrics.all(for: scenario),
                warmupIterations: 0,
                maxDuration: .seconds(3600),
                maxIterations: scenario.runs,
                skip: scenario.skipReason != nil,
                thresholds: PlaybackMetrics.thresholds(for: scenario)
            )
        ) { benchmark async throws in
            for (metric, value) in try await Iteration.spawn(worker, scenario: scenario) {
                benchmark.measurement(metric, value)
            }
        }
    }
}
