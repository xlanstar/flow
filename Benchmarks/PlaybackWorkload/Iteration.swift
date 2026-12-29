public import Benchmark
import BenchmarkSupport
public import Foundation

/// One iteration of a scenario in its own `PlaybackWorker` process (docs/benchmark.md#infrastructure): heap, lifetime peak
/// footprint, and first-use costs then belong to that iteration alone instead of carrying over to the next.
public enum Iteration {
    /// The worker's output file.
    private struct Result: Codable {
        var metrics: [String: Int] = [:]
        var failure: String?
    }

    /// Benchmark side: runs `worker` for one iteration of `scenario` and returns its metrics.
    public static func spawn(_ worker: URL, scenario: Scenario) async throws -> [(BenchmarkMetric, Int)] {
        let output = FileManager.default.temporaryDirectory.appending(path: "flow-playback-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: output) }
        let process = Process()
        process.executableURL = worker
        process.arguments = [scenario.name, output.path]
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            process.terminationHandler = { _ in continuation.resume() }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
        guard let data = try? Data(contentsOf: output), let result = try? JSONDecoder().decode(Result.self, from: data) else {
            throw PlaybackError.workload("\(worker.lastPathComponent) exited with \(process.terminationStatus) and no result")
        }
        if let failure = result.failure { throw PlaybackError.workload(failure) }
        let metrics = Dictionary(uniqueKeysWithValues: PlaybackMetrics.all(for: scenario).map { ($0.description, $0) })
        return try result.metrics.sorted { $0.key < $1.key }.map { name, value in
            guard let metric = metrics[name] else { throw PlaybackError.workload("unexpected metric \(name)") }
            return (metric, value)
        }
    }

    /// Worker side: runs one iteration of the scenario named `arguments[1]` and writes its metrics to `arguments[2]`.
    public static func work(_ arguments: [String]) async -> Int32 {
        guard arguments.count == 3 else {
            FileHandle.standardError.write(Data("usage: PlaybackWorker <scenario> <output>\n".utf8))
            return 64
        }
        var result = Result()
        do {
            guard let scenario = Scenario.all.first(where: { $0.name == arguments[1] }) else {
                throw PlaybackError.workload("unknown scenario \(arguments[1])")
            }
            // Render above decode, as in Flow.app (docs/benchmark.md#infrastructure).
            try Environment.adoptForegroundRole()
            ExternalProcesses.recordPreexisting(Scenario.externalProcesses)
            for (metric, value) in try await run(scenario) {
                result.metrics[metric.description] = value
            }
            // Thermal state can degrade mid-benchmark.
            result.failure = Environment.failure(audio: true)
        } catch {
            result.failure = "\(error)"
        }
        do {
            try JSONEncoder().encode(result).write(to: URL(filePath: arguments[2]))
        } catch {
            FileHandle.standardError.write(Data("PlaybackWorker: \(error)\n".utf8))
            return 1
        }
        return result.failure == nil ? 0 : 1
    }
}

/// One run (docs/benchmark.md#scenarios-and-corpus): only the window after warmup and operations is measured.
private func run(_ scenario: Scenario) async throws -> [(BenchmarkMetric, Int)] {
    let workload = try await PlayerWorkload(scenario)
    if case .open = scenario.measure {
        return try await runOpen(workload)
    }
    let values: [(BenchmarkMetric, Int)]
    do {
        try await workload.prepare()
        try await workload.run(for: scenario.warmup)
        for operation in scenario.operations {
            try await workload.perform(operation)
        }

        let start = try await Snapshot.take(externalProcesses: Scenario.externalProcesses, workload: workload.sample())
        let own = try await window(scenario, workload)
        let end = try await Snapshot.take(externalProcesses: Scenario.externalProcesses, workload: workload.sample())
        let allocations = try await Allocations.measure(
            workload, from: start.threads, to: end.threads, names: Scenario.engineThreads
        )

        var presentations: [PresentationRecorder.Sample] = []
        if let first = start.workload.player, let last = end.workload.player {
            presentations = workload.recorder.samples(first.presentations..<last.presentations)
        }
        values = measurements(
            from: start, to: end, presentations: presentations, allocations: allocations, refreshRate: scenario.refreshRate
        ) + own
        for operation in scenario.operationsAfter {
            try await workload.perform(operation)
        }
    } catch {
        await workload.finish()
        throw error
    }
    await workload.finish()
    return values
}

/// The measured window; returns metrics of its own kind, e.g. seek latency.
private func window(_ scenario: Scenario, _ workload: PlayerWorkload) async throws -> [(BenchmarkMetric, Int)] {
    typealias Metric = PlaybackMetrics
    switch scenario.measure {
    case .steady(let duration):
        try await workload.run(for: duration)
        return []
    case .seeks(let offsets, let interval):
        let latencies = try await workload.seekLatencies(offsets, interval: interval).sorted()
        return [
            (Metric.seekFirstFrameP50, Int(percentile(latencies, 0.5) / 1000)),
            (Metric.seekFirstFrameP90, Int(percentile(latencies, 0.9) / 1000)),
        ]
    case .reselections(let values, let start, let interval):
        let times = try await workload.reselections(values, start: start, interval: interval)
        let latencies = times.map(\.firstFrame).sorted()
        return [
            (Metric.reselectFirstFrameP50, Int(percentile(latencies, 0.5) / 1000)),
            (Metric.reselectFirstFrameP90, Int(percentile(latencies, 0.9) / 1000)),
            (Metric.reselectStallP90, Int(percentile(times.map(\.stall).sorted(), 0.9) / 1000)),
        ]
    case .open:
        throw PlaybackError.workload("\(scenario.name): open has no window")
    }
}

/// PERF-02 engine part: the whole start is the measured window, the first in the process.
private func runOpen(_ player: PlayerWorkload) async throws -> [(BenchmarkMetric, Int)] {
    typealias Metric = PlaybackMetrics
    let times: StartupTimes
    do {
        times = try await player.start()
    } catch {
        await player.finish()
        throw error
    }
    let snapshot = try await Snapshot.take(externalProcesses: [], workload: player.sample())
    await player.finish()

    func microseconds(_ nanoseconds: UInt64) -> Int { Int(nanoseconds / 1000) }
    return [
        (Metric.startupActivate, microseconds(times.activated)),
        (Metric.startupAttach, microseconds(times.attached - times.activated)),
        (Metric.startupOpen, microseconds(times.opened - times.attached)),
        (Metric.startupLoadToFirstFrame, microseconds(times.firstFrame - times.attached)),
        (Metric.startupLoadToRestart, microseconds(times.restarted - times.attached)),
        (Metric.startupFirstFrame, microseconds(times.firstFrame)),
    ] + memory(snapshot)
}
