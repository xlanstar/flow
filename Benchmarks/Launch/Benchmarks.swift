import AppKit
import Benchmark
import BenchmarkSupport
import Darwin
import Foundation

/// Opening a clip in Flow.app from Finder, until its first frame is on screen (PERF-02, docs/benchmark.md#pause-first-frame-and-pacing).
struct Scenario: Sendable {
    var name: String
    /// Purges the file cache before each launch; dyld's shared cache stays resident.
    var cold: Bool

    static let corpus = "gen-2160p60-hevc10-hdr10"
    static let runs = 10
    static let all = [Scenario(name: "cold", cold: true), Scenario(name: "warm", cold: false)]
}

// Entry point required by BenchmarkPlugin.
let benchmarks: @Sendable () -> Void = {
    Benchmark.setup = {
        try Environment.setUp(display: true, audio: true)
    }
    for scenario in Scenario.all {
        Benchmark(
            scenario.name,
            configuration: .init(
                metrics: LaunchMetrics.all,
                // Also cold: the first launch in the empty home creates the playback history, on the path to the first
                // frame (docs/benchmark.md#baseline-and-gates); `purge` still runs before every launch.
                warmupIterations: 1,
                maxDuration: .seconds(3600),
                maxIterations: Scenario.runs,
                thresholds: LaunchMetrics.thresholds
            )
        ) { benchmark async throws in
            try await run(scenario, benchmark)
        }
    }
}

private func run(_ scenario: Scenario, _ benchmark: Benchmark) async throws {
    for (metric, value) in try await launch(cold: scenario.cold) {
        benchmark.measurement(metric, value)
    }
    if let failure = Environment.failure(display: true, audio: true) {
        benchmark.error(failure)
    }
}

/// One launch, quit afterwards.
@MainActor
private func launch(cold: Bool) async throws -> [(BenchmarkMetric, Int)] {
    guard let app = FlowApp.url else { throw BenchmarkFailure(FlowApp.missing) }
    guard let bundle = Bundle(url: app)?.bundleIdentifier else { throw BenchmarkFailure("\(app.path): no bundle identifier") }
    // A running instance would receive the file instead.
    guard NSRunningApplication.runningApplications(withBundleIdentifier: bundle).isEmpty else {
        throw BenchmarkFailure("Flow is already running; quit it first")
    }
    let clip = try Corpus.url(for: Scenario.corpus)
    if cold { try await purge() }

    let stream = try await SignpostStream.start()
    defer { stream.stop() }
    let opened = mach_continuous_time()
    let flow = try await NSWorkspace.shared.open([clip], withApplicationAt: app, configuration: .launch)
    let values: [(BenchmarkMetric, Int)]
    do {
        values = try await measure(flow.processIdentifier, opened: opened, stream: stream)
    } catch {
        await quit(flow)
        throw error
    }
    await quit(flow)
    // Let the decoder service exit before the next launch.
    try await Task.sleep(for: .seconds(2))
    return values
}

/// Waits for the first `Present` and the end of `Load`.
@MainActor
private func measure(_ pid: Int32, opened: UInt64, stream: SignpostStream) async throws -> [(BenchmarkMetric, Int)] {
    typealias Metric = LaunchMetrics
    let deadline = ContinuousClock.now + .seconds(15)
    while true {
        let events = stream.events(of: pid)
        func first(_ name: String, _ type: String) -> UInt64? {
            events.first { $0.signpostName == name && $0.signpostType == type }?.machTimestamp
        }
        if let present = first("Present", "event"), let restart = first("Load", "end") {
            guard let activate = first("Activate", "begin"), let load = first("Load", "begin") else {
                throw BenchmarkFailure("missing Activate or Load signposts")
            }
            guard let start = MachTime.processStart(pid) else { throw BenchmarkFailure("Flow exited") }
            var values = [
                (Metric.open, MachTime.microseconds(from: opened, to: start)),
                (Metric.activate, MachTime.microseconds(from: start, to: activate)),
                (Metric.load, MachTime.microseconds(from: start, to: load)),
                (Metric.firstFrame, MachTime.microseconds(from: start, to: present)),
                (Metric.restart, MachTime.microseconds(from: start, to: restart)),
            ]
            // Optional, so `FLOW_BENCH_APP` can be a build older than these signposts.
            let activated = events.last { $0.signpostName == "Activate" && $0.signpostType == "end" && $0.machTimestamp <= load }
            let stages = [
                (Metric.activateEnd, activated?.machTimestamp),
                (Metric.openFile, first("Open", "event")),
                (Metric.window, first("Window", "event")),
                (Metric.firstRender, first("Render", "begin")),
            ]
            for case (let metric, let time?) in stages {
                values.append((metric, MachTime.microseconds(from: start, to: time)))
            }
            if let begin = first("History", "begin"), let end = first("History", "end") {
                values.append((Metric.history, MachTime.microseconds(from: begin, to: end)))
            }
            return values
        }
        guard ContinuousClock.now < deadline else {
            // The display link stops while the window is occluded.
            throw BenchmarkFailure("no first frame within 15 s; keep the window visible")
        }
        try await Task.sleep(for: .milliseconds(20))
    }
}

/// `sudo purge`; `scripts/bench.sh launch` asks for the password first.
private func purge() async throws {
    let process = Process()
    process.executableURL = URL(filePath: "/usr/bin/sudo")
    process.arguments = ["-n", "/usr/sbin/purge"]
    process.standardError = FileHandle.nullDevice
    try process.run()
    while process.isRunning {
        try await Task.sleep(for: .milliseconds(50))
    }
    guard process.terminationStatus == 0 else { throw BenchmarkFailure("cold needs `sudo purge`; run `sudo -v` first") }
}

@MainActor
private func quit(_ app: NSRunningApplication) async {
    app.terminate()
    let deadline = ContinuousClock.now + .seconds(10)
    while !app.isTerminated, ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(100))
    }
    if !app.isTerminated {
        FileHandle.standardError.write(Data("warning: Flow did not quit; killed\n".utf8))
        app.forceTerminate()
    }
}

/// Converts between the clocks of `log` (`mach_continuous_time`) and process creation (`mach_absolute_time`).
enum MachTime {
    private static let nanosecondsPerTick: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom)
    }()

    static func microseconds(from start: UInt64, to end: UInt64) -> Int {
        Int((Double(Int64(bitPattern: end &- start)) * nanosecondsPerTick / 1000).rounded())
    }

    /// Creation of `pid` in `mach_continuous_time`; `nil` once it exited.
    static func processStart(_ pid: Int32) -> UInt64? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        guard result == 0 else { return nil }
        // The two clocks differ by the time asleep since boot, which does not change while awake.
        return info.ri_proc_start_abstime &+ (mach_continuous_time() &- mach_absolute_time())
    }
}

@MainActor
extension NSWorkspace.OpenConfiguration {
    /// Like opening from Finder, with no restored windows (as in Compete), plus `FLOW_BENCH_APP_ARGUMENTS` for an A/B.
    static var launch: NSWorkspace.OpenConfiguration {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.arguments = ["-ApplePersistenceIgnoreState", "YES", "-NSQuitAlwaysKeepsWindows", "NO"] + FlowApp.arguments
        return configuration
    }
}
