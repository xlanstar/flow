import Benchmark

/// Custom metrics (docs/benchmark.md#comparison-with-other-players); report only. Per-frame values divide by the content's frames in the window.
enum CompeteMetrics {
    /// Player, decoder service, and their sum.
    enum Group: String, CaseIterable {
        case player
        /// `VTDecoderXPCService` instances started for the player.
        case decoder
        case total
    }

    static func cpuPercentX100(_ group: Group) -> BenchmarkMetric { metric("\(group).cpuPercentX100") }
    /// Share of CPU time on performance cores.
    static func performanceCorePercent(_ group: Group) -> BenchmarkMetric { metric("\(group).performanceCorePercent") }
    static func instructionsPerFrame(_ group: Group) -> BenchmarkMetric { metric("\(group).instructionsPerFrame") }
    /// `ri_energy_nj`; CPU energy only.
    static func powerMilliwatts(_ group: Group) -> BenchmarkMetric { metric("\(group).powerMilliwatts") }
    static func physFootprintBytes(_ group: Group) -> BenchmarkMetric { metric("\(group).physFootprintBytes") }
    /// GPU busy time of the group's Metal clients ÷ wall time.
    static func gpuPercentX100(_ group: Group) -> BenchmarkMetric { metric("\(group).gpuPercentX100") }

    /// Compositing; includes every other app on screen.
    static let windowServerGPUPercentX100 = metric("windowServer.gpuPercentX100")
    /// Mean of the system-wide `Device Utilization %`, sampled every 100 ms.
    static let gpuDeviceUtilizationPercent = metric("gpu.deviceUtilizationPercent")
    /// 1 when the window was placed at `Player.windowFrame`; 0 when AppleScript was denied.
    static let windowPlaced = metric("environment.windowPlaced")

    static let all: [BenchmarkMetric] = Group.allCases.flatMap { group in
        [
            cpuPercentX100(group), performanceCorePercent(group), instructionsPerFrame(group), powerMilliwatts(group),
            physFootprintBytes(group), gpuPercentX100(group),
        ]
    } + [windowServerGPUPercentX100, gpuDeviceUtilizationPercent, windowPlaced]

    /// No gates: competitors and the screen are outside our control. Unlisted metrics would get ±5% by default.
    static var thresholds: [BenchmarkMetric: BenchmarkThresholds] {
        Dictionary(uniqueKeysWithValues: all.map { ($0, BenchmarkThresholds()) })
    }

    /// Values of `delta` for `group` over `seconds` with `frames` content frames.
    static func values(_ delta: GroupDelta, group: Group, seconds: Double, frames: Double) -> [(BenchmarkMetric, Int)] {
        func percentX100(_ ns: UInt64) -> Int { Int((Double(ns) / (seconds * 1e9) * 10_000).rounded()) }
        let performance = delta.cpuTimeNanoseconds > 0 ? Double(delta.performanceCoreTimeNanoseconds) / Double(delta.cpuTimeNanoseconds) * 100 : 0
        return [
            (cpuPercentX100(group), percentX100(delta.cpuTimeNanoseconds)),
            (performanceCorePercent(group), Int(performance.rounded())),
            (instructionsPerFrame(group), frames > 0 ? Int(Double(delta.instructions) / frames) : 0),
            (powerMilliwatts(group), Int((Double(delta.energyNj) / 1e6 / seconds).rounded())),
            (physFootprintBytes(group), Int(delta.physFootprint)),
            (gpuPercentX100(group), percentX100(delta.gpuTimeNanoseconds)),
        ]
    }

    private static func metric(_ name: String) -> BenchmarkMetric {
        .custom(name, polarity: .prefersSmaller, useScalingFactor: false)
    }
}
