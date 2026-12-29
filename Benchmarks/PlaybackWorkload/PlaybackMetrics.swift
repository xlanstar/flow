public import Benchmark
import FlowDiagnostics
import Foundation

/// Custom metrics (docs/benchmark.md#metrics). Values are `Int`, so fractional ones carry an `X100` suffix.
public enum PlaybackMetrics {
    // CPU
    static let cpuPercentX100 = metric("cpuPercentX100")
    /// This process plus `Scenario.externalProcesses` (PERF-01 counts `VTDecoderXPCService`).
    static let totalCPUPercentX100 = metric("totalCPUPercentX100")
    static let instructionsPerFrame = metric("instructionsPerFrame")
    /// This process plus `Scenario.externalProcesses`. Unlike CPU%, independent of P/E core placement and frequency.
    static let totalInstructionsPerFrame = metric("totalInstructionsPerFrame")
    static let cyclesPerFrame = metric("cyclesPerFrame")
    /// Share of CPU time on performance cores; explains CPU% that moves without `instructionsPerFrame` moving.
    static let performanceCorePercent = metric("performanceCorePercent")
    static let fpsX100 = metric("fpsX100", polarity: .prefersLarger)
    static let frames = metric("frames", polarity: .prefersLarger)
    static let pkgIdleWakeupsPerSecondX100 = metric("pkgIdleWakeupsPerSecondX100")
    static let interruptWakeupsPerSecondX100 = metric("interruptWakeupsPerSecondX100")
    static let powerMilliwatts = metric("powerMilliwatts")
    /// This process plus `Scenario.externalProcesses`.
    static let totalPowerMilliwatts = metric("totalPowerMilliwatts")
    /// CPU time of `Scenario.engineThreads` in the window; 0 while paused or ended.
    static let engineThreadsCPUMicroseconds = metric("engineThreadsCPUMicroseconds")

    /// Heap allocations on `Scenario.engineThreads` in the `Allocations` window after the measured one, or 0 if they
    /// did not run in the measured one (docs/benchmark.md#memory).
    static let engineThreadsMallocs = metric("engineThreadsMallocs")
    /// `engineThreadsMallocs` per frame presented in the `Allocations` window; 0 while paused or ended.
    static let engineThreadsMallocsPerFrame = metric("engineThreadsMallocsPerFrame")

    // Memory: the GPU driver's per-process memory is tagged graphics, so gate the rest (docs/benchmark.md#memory).
    static let physFootprintBytes = metric("physFootprintBytes")
    static let physFootprintPeakBytes = metric("physFootprintPeakBytes")
    static let graphicsFootprintBytes = metric("graphicsFootprintBytes")
    static let nonGraphicsFootprintBytes = metric("nonGraphicsFootprintBytes")
    /// Counts each decoded surface once per plane texture, so about twice its decoded surfaces (docs/benchmark.md#memory).
    static let metalAllocatedBytes = metric("metalAllocatedBytes")
    /// Decoded surfaces the presenter's texture cache holds at the end of the window: the decoder pool's working set.
    static let decodedSurfaces = metric("decodedSurfaces")
    /// `IOSurfaceGetAllocSize` of `decodedSurfaces`, each once; owned by `VTDecoderXPCService` for hardware decode.
    static let decodedSurfaceBytes = metric("decodedSurfaceBytes")
    /// Highest `decodedSurfaces` since the player started, including startup.
    static let decodedSurfacesPeak = metric("decodedSurfacesPeak")

    // GPU and structure (docs/benchmark.md#structural-metrics)
    static let gpuTimeNanosecondsP50 = metric("gpuTimeNanosecondsP50")
    static let gpuTimeNanosecondsP95 = metric("gpuTimeNanosecondsP95")
    /// Passes per frame the runtime encoded.
    static let passCount = metric("passCount")
    /// Frames whose encoded pass count differs from `DisplayPlan`.
    static let passCountMismatch = metric("passCountMismatch")
    /// Frames whose sampled textures were not views of the decoded IOSurface.
    static let surfaceMismatches = metric("surfaceMismatches")

    // Pacing
    static let framesDropped = metric("framesDropped")
    static let framesLate = metric("framesLate")
    /// Frames discarded because the `FrameQueue` was full.
    static let framesOverflowed = metric("framesOverflowed")
    /// p95 of how far each display interval is from the PTS interval rounded down or up to whole refreshes, so 3:2
    /// cadence counts 0; a frame shows at its vsync, or a refresh later per refresh it is late.
    static let presentJitterMicrosecondsP95 = metric("presentJitterMicrosecondsP95")
    /// Frames off the content's cadence on the display (`cadenceBreaks(_:refreshNanoseconds:)`): repeated or skipped
    /// ones, which `presentJitterMicrosecondsP95` rounds away. A late virtual vsync skips refreshes, so it gets a budget.
    static let cadenceBreaks = metric("cadenceBreaks")
    /// Presenter vsync callbacks; 0 while paused (PERF-04).
    static let vsyncs = metric("vsyncs")

    // Startup (PERF-02 engine part); boundaries match the `FlowSignpost` intervals.
    /// `FlowPlayer` creation: the `Activate` intervals.
    static let startupActivate = metric("startup.activateMicroseconds")
    /// Render thread start and presenter creation.
    static let startupAttach = metric("startup.attachMicroseconds")
    /// `load` until the media is open and components are made: the `Make` intervals.
    static let startupOpen = metric("startup.openMicroseconds")
    /// `load` until the first frame is presented.
    static let startupLoadToFirstFrame = metric("startup.loadToFirstFrameMicroseconds")
    /// `load` until `playbackRestart`: the `Load` interval, including `AudioStart`.
    static let startupLoadToRestart = metric("startup.loadToRestartMicroseconds")
    /// Player creation until the first frame is presented; PERF-02 budget.
    static let startupFirstFrame = metric("startup.firstFrameMicroseconds")
    static let startup = [startupActivate, startupAttach, startupOpen, startupLoadToFirstFrame, startupLoadToRestart, startupFirstFrame]

    // Seek: exact seek command to the first frame at the target, over the seeks of one run.
    static let seekFirstFrameP50 = metric("seek.firstFrameMicrosecondsP50")
    static let seekFirstFrameP90 = metric("seek.firstFrameMicrosecondsP90")

    // Module reselection: `modules.disabled` set to the first frame of the new generation, and the longest time one
    // frame stayed shown around it, over the switches of one run.
    static let reselectFirstFrameP50 = metric("reselect.firstFrameMicrosecondsP50")
    static let reselectFirstFrameP90 = metric("reselect.firstFrameMicrosecondsP90")
    static let reselectStallP90 = metric("reselect.stallMicrosecondsP90")

    // Environment, recorded but not gated (docs/benchmark.md#baseline-and-gates); 1 = true.
    static let displayAsleep = metric("environment.displayAsleep")
    static let screenLocked = metric("environment.screenLocked")
    /// Measured window start since the worker started.
    static let windowStartMilliseconds = metric("environment.windowStartMilliseconds")
    /// Most counted `VTDecoderXPCService` instances alive at the window's start or end.
    static let vtDecoderInstances = metric("environment.vtDecoderInstances")
    /// Earliest and latest start of those instances since the worker started; 0 if none.
    static let vtDecoderFirstStartMilliseconds = metric("environment.vtDecoderFirstStartMilliseconds")
    static let vtDecoderLastStartMilliseconds = metric("environment.vtDecoderLastStartMilliseconds")

    static func counter(_ counter: FlowMetrics.Counter) -> BenchmarkMetric {
        metric("counters.\(counter.rawValue)")
    }

    static func threadCPU(_ name: String) -> BenchmarkMetric {
        metric("threads.\(name).cpuPercentX100")
    }

    /// Heap allocations on the thread in the `Allocations` window.
    static func threadMallocs(_ name: String) -> BenchmarkMetric {
        metric("threads.\(name).mallocs")
    }

    static func processCPU(_ name: String) -> BenchmarkMetric {
        metric("processes.\(name).cpuPercentX100")
    }

    /// `ri_phys_footprint` at the end of the window, summed over the process's instances.
    static func processFootprint(_ name: String) -> BenchmarkMetric {
        metric("processes.\(name).physFootprintBytes")
    }

    static func processInstructions(_ name: String) -> BenchmarkMetric {
        metric("processes.\(name).instructionsPerFrame")
    }

    static func processPerformanceCores(_ name: String) -> BenchmarkMetric {
        metric("processes.\(name).performanceCorePercent")
    }

    static func processPower(_ name: String) -> BenchmarkMetric {
        metric("processes.\(name).powerMilliwatts")
    }

    /// Per external process, in `Measurements` order.
    static func external(_ name: String) -> [BenchmarkMetric] {
        [processCPU(name), processFootprint(name), processInstructions(name), processPerformanceCores(name), processPower(name)]
    }

    /// Default median regression gate against the baseline, percent (docs/benchmark.md#baseline-and-gates).
    /// CPU% is not compared: the same work reads 2× apart depending on P/E core placement (docs/benchmark.md#cpu). Nor is
    /// GPU time: the same work reads 20–45% apart with the GPU's frequency state (docs/benchmark.md#gpu).
    static let gated: [BenchmarkMetric: Double] = [
        instructionsPerFrame: 5,
        totalInstructionsPerFrame: 5,
        // Allocator and VideoToolbox pool timing.
        nonGraphicsFootprintBytes: 10,
        // One more 4K P010 surface is +20% at 5 surfaces.
        decodedSurfaceBytes: 10,
        startupFirstFrame: 10,
        // Its run median moves ~4% between History/ records; the p50's moves up to 21%, so only the p90 is gated.
        seekFirstFrameP90: 10,
        // The rest come from the system and FFmpeg, so only guard against growth.
        engineThreadsMallocsPerFrame: 15,
    ]

    /// Custom metrics only: package-benchmark's built-in ones measure the benchmark process, not the `PlaybackWorker`
    /// process that runs each iteration (`Iteration`).
    public static func all(for scenario: Scenario) -> [BenchmarkMetric] {
        let memory = [physFootprintBytes, physFootprintPeakBytes, graphicsFootprintBytes, nonGraphicsFootprintBytes, metalAllocatedBytes]
        let environment = [displayAsleep, screenLocked]
        if case .open = scenario.measure {
            return startup + memory + environment
        }
        var result: [BenchmarkMetric] = [
            cpuPercentX100, instructionsPerFrame, cyclesPerFrame, performanceCorePercent, fpsX100, frames,
            pkgIdleWakeupsPerSecondX100, interruptWakeupsPerSecondX100, powerMilliwatts,
        ]
            + memory + environment
            + [windowStartMilliseconds, vtDecoderInstances, vtDecoderFirstStartMilliseconds, vtDecoderLastStartMilliseconds]
            + FlowMetrics.Counter.allCases.map(counter)
            + (Scenario.engineThreads + ["other"]).map(threadCPU)
            + Scenario.engineThreads.map(threadMallocs)
            + Scenario.externalProcesses.flatMap(external)
            + [totalCPUPercentX100, totalInstructionsPerFrame, totalPowerMilliwatts]
            + [
                engineThreadsCPUMicroseconds, engineThreadsMallocs, engineThreadsMallocsPerFrame, gpuTimeNanosecondsP50,
                gpuTimeNanosecondsP95, passCount, passCountMismatch, surfaceMismatches, framesDropped, framesLate,
                framesOverflowed, presentJitterMicrosecondsP95, cadenceBreaks, vsyncs, decodedSurfaces, decodedSurfaceBytes,
                decodedSurfacesPeak,
            ]
        switch scenario.measure {
        case .seeks:
            result += [seekFirstFrameP50, seekFirstFrameP90]
        case .reselections:
            result += [reselectFirstFrameP50, reselectFirstFrameP90, reselectStallP90]
        case .steady, .open:
            break
        }
        return result
    }

    /// `FLOW_BENCH_GATE=budget` (`scripts/bench.sh` for `thresholds check`): every metric is compared exactly at p90, so
    /// metrics listed in `Thresholds/` fail above their budget. Otherwise thresholds are against the baseline.
    static let budgetGate = ProcessInfo.processInfo.environment["FLOW_BENCH_GATE"] == "budget"

    /// Every metric gets an explicit entry: package-benchmark applies ±5% at p25–p75 to unlisted ones.
    public static func thresholds(for scenario: Scenario) -> [BenchmarkMetric: BenchmarkThresholds] {
        let metrics = all(for: scenario)
        if budgetGate {
            // Only metrics in `Thresholds/` are checked; below budget is reported as an improvement.
            return Dictionary(uniqueKeysWithValues: metrics.map { ($0, BenchmarkThresholds(absolute: [.p90: 0])) })
        }
        var result = Dictionary(uniqueKeysWithValues: metrics.map { ($0, BenchmarkThresholds()) })
        for (metric, percent) in gated.merging(scenario.relativeRegression, uniquingKeysWith: { $1 })
            where result[metric] != nil && !scenario.ungated.contains(metric) {
            result[metric] = BenchmarkThresholds(relative: [.p50: percent])
        }
        for metric in scenario.deterministic {
            result[metric] = BenchmarkThresholds(absolute: BenchmarkThresholds.Absolute.strict)
        }
        return result
    }

    private static func metric(_ name: String, polarity: BenchmarkMetric.Polarity = .prefersSmaller) -> BenchmarkMetric {
        .custom(name, polarity: polarity, useScalingFactor: false)
    }
}
