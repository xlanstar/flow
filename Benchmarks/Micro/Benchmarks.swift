import Benchmark
import BenchmarkSupport

// Entry point required by BenchmarkPlugin; each subject registers from its own file.
let benchmarks: @Sendable () -> Void = {
    Benchmark.setup = {
        try Environment.setUp()
    }
    // Thermal state can degrade mid-benchmark.
    Benchmark.teardown = {
        try Environment.check()
    }
    displayGraphBenchmarks()
    flowMetricsBenchmarks()
    mediaTimeBenchmarks()
    // Hot paths by thread (docs/architecture/engine.md#thread-classes). Audio render:
    audioRendererBenchmarks()
    audioRenderStateBenchmarks()
    pcmResamplerBenchmarks()
    playbackClockBenchmarks()
    pcmBufferBenchmarks()
    sampleRingBenchmarks()
    // Render, including Metal's presented handler:
    frameSelectorBenchmarks()
    overlaySelectorBenchmarks()
    renderLoopBenchmarks()
    displayProgramBenchmarks()
    displayEncoderBenchmarks()
    metalDisplayPipelineBenchmarks()
    presentationLogBenchmarks()
    presenterBridgeBenchmarks()
    surfaceTextureCacheBenchmarks()
    continuationBenchmarks()
    // Demux and decode, including VideoToolbox's callback:
    spscRingBenchmarks()
    packetQueueBenchmarks()
    packetWorkerBenchmarks()
    sampleBufferBenchmarks()
    pictureOrderBenchmarks()
    videoFrameSinkBenchmarks()
    frameReorderBenchmarks()
    loudnessMeterBenchmarks()
    audioDecoderBenchmarks()
    externalModuleBenchmarks()
    // Subtitle:
    libassRendererBenchmarks()
    // Frame Graph, off the hot paths:
    mockFrameSegmentBenchmarks()
}

/// Allocations stay 0 (zero values in Thresholds/); instructions within 1% of the baseline median; wall clock is reported only.
// Instructions compare the median process (docs/benchmark.md#baseline-and-gates), which moves at most 0.3% on hot paths.
// Computed: `BenchmarkThresholds` is not `Sendable`.
var microThresholds: [BenchmarkMetric: BenchmarkThresholds] {
    [
        .mallocCountTotal: BenchmarkThresholds(absolute: [.p0: 0, .p25: 0, .p50: 0, .p75: 0, .p90: 0, .p99: 0, .p100: 0]),
        .instructions: BenchmarkThresholds(relative: [.p50: 1]),
        .wallClock: BenchmarkThresholds(),
    ]
}

/// Allocation counts compared with the baseline through p90 only: Metal and Swift tasks allocate in the odd sample, so
/// above p90 the count moves by one or two between processes (docs/benchmark.md#baseline-and-gates).
var allocationsThroughP90: BenchmarkThresholds {
    BenchmarkThresholds(absolute: [.p0: 0, .p25: 0, .p50: 0, .p75: 0, .p90: 0])
}

/// One process of several (`micro_runs` in `scripts/bench.sh`). Pick the `scalingFactor` that keeps a sample at 10 µs or
/// more, nearest 100 µs: measuring adds about 0.5 µs to each sample, and longer samples leave few in this window. Exact
/// allocation counts stay at `.one`, so Thresholds/ holds the count of each call; so do calls that must each start idle.
let microDuration = Duration.milliseconds(200)

/// Data-plane hot paths are allocation-free by design: any allocation is a regression. Instructions within 2% for code
/// that enters the kernel on every call; `nil` reports them only. `besideTask`: a Swift task runs beside the measured
/// calls, so allocations are compared through p90 only.
func hotPathConfiguration(
    _ scale: BenchmarkScalingFactor, instructionsPercent: Double? = 1, besideTask: Bool = false
) -> Benchmark.Configuration {
    var thresholds = microThresholds
    thresholds[.instructions] = instructionsPercent.map { BenchmarkThresholds(relative: [.p50: $0]) } ?? BenchmarkThresholds()
    if besideTask {
        thresholds[.mallocCountTotal] = allocationsThroughP90
    }
    return .init(
        metrics: [.mallocCountTotal, .instructions, .wallClock], scalingFactor: scale, maxDuration: microDuration,
        thresholds: thresholds
    )
}

/// For code that allocates by design (the control plane, or a library on every call): Thresholds/ holds the exact count,
/// so any change in allocations is structural. Instructions within 2% by default: with the allocator and system
/// frameworks on every call, the median process moves up to 0.5%.
func exactAllocationConfiguration(
    _ scale: BenchmarkScalingFactor, instructionsPercent: Double = 2
) -> Benchmark.Configuration {
    .init(
        metrics: [.mallocCountTotal, .instructions, .wallClock], scalingFactor: scale, maxDuration: microDuration,
        thresholds: [
            .mallocCountTotal: allocationsThroughP90,
            .instructions: BenchmarkThresholds(relative: [.p50: instructionsPercent]),
            .wallClock: BenchmarkThresholds(),
        ]
    )
}
