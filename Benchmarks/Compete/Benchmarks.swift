import Benchmark
import BenchmarkSupport
import Foundation

/// One player playing one clip on screen (docs/benchmark.md#comparison-with-other-players).
struct Scenario: Sendable {
    var player: Player
    var corpus: String
    var frameRate: Double
    var name: String

    struct Clip {
        var name: String
        var corpus: String
        var frameRate: Double
    }

    static let clips = [
        Clip(name: "4k-hevc10-60p", corpus: "gen-2160p60-hevc10-hdr10", frameRate: 60),
        Clip(name: "1080p-h264-24p", corpus: "gen-1080p24-h264", frameRate: 24_000 / 1001),
    ]
    static let warmup = Duration.seconds(5)
    // The generated clips are at least 20 s; warmup plus the window stays before EOF.
    static let duration = Duration.seconds(10)
    static let runs = 3

    static let all: [Scenario] = clips.flatMap { clip in
        Player.all.map { Scenario(player: $0, corpus: clip.corpus, frameRate: clip.frameRate, name: "\($0.name)-\(clip.name)") }
    }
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
                metrics: CompeteMetrics.all,
                warmupIterations: 0,
                maxDuration: .seconds(3600),
                maxIterations: Scenario.runs,
                skip: scenario.player.missing != nil,
                thresholds: CompeteMetrics.thresholds
            )
        ) { benchmark async throws in
            try await run(scenario, benchmark)
        }
    }
}

private func run(_ scenario: Scenario, _ benchmark: Benchmark) async throws {
    typealias Metric = CompeteMetrics
    // A fresh path alone in its folder: players resume by path, and IINA queues the folder's other clips.
    let folder = FileManager.default.temporaryDirectory.appending(path: "flow-compete-\(UUID().uuidString)")
    let url = try folder.appending(path: Corpus.url(for: scenario.corpus).lastPathComponent)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.copyItem(at: Corpus.url(for: scenario.corpus), to: url)

    let decoders = Set(ProcessLister.pids(named: "VTDecoderXPCService"))
    let player = try await RunningPlayer.launch(scenario.player, url: url)
    do {
        try await Task.sleep(for: .seconds(1.5))
        // The display link stops while occluded, so the window must be visible and in front.
        let placed = await player.placeWindow()
        try await Task.sleep(for: Scenario.warmup - .seconds(1.5))

        // VideoToolbox runs one service instance per client process.
        let decoderPIDs = ProcessLister.pids(named: "VTDecoderXPCService").filter { !decoders.contains($0) }
        guard !decoderPIDs.isEmpty else { throw BenchmarkFailure("\(scenario.name): no VTDecoderXPCService; not playing") }
        var gpu = GPUSampler.clients()
        let windowServer = gpu.values.filter { $0.name == "WindowServer" }.map(\.pid)
        let startPlayer = GroupSample.take([player.pid], gpu: gpu)
        let startDecoder = GroupSample.take(decoderPIDs, gpu: gpu)
        let startWindowServer = GroupSample.take(windowServer, gpu: gpu)
        let started = ContinuousClock.now

        benchmark.startMeasurement()
        var utilization: [Int] = []
        while ContinuousClock.now - started < Scenario.duration {
            try await Task.sleep(for: .milliseconds(100))
            if let value = GPUSampler.deviceUtilization() { utilization.append(value) }
        }
        benchmark.stopMeasurement()

        let elapsed = ContinuousClock.now - started
        gpu = GPUSampler.clients()
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let frames = seconds * scenario.frameRate
        let playerDelta = GroupDelta(from: startPlayer, to: GroupSample.take([player.pid], gpu: gpu))
        let decoderDelta = GroupDelta(from: startDecoder, to: GroupSample.take(decoderPIDs, gpu: gpu))
        let windowServerDelta = GroupDelta(from: startWindowServer, to: GroupSample.take(windowServer, gpu: gpu))
        guard decoderDelta.instructions > 0 else { throw BenchmarkFailure("\(scenario.name): decoder idle; not playing") }

        var values = Metric.values(playerDelta, group: .player, seconds: seconds, frames: frames)
            + Metric.values(decoderDelta, group: .decoder, seconds: seconds, frames: frames)
            + Metric.values(playerDelta + decoderDelta, group: .total, seconds: seconds, frames: frames)
        values.append((Metric.windowServerGPUPercentX100, Int((Double(windowServerDelta.gpuTimeNanoseconds) / (seconds * 1e5)).rounded())))
        values.append((Metric.gpuDeviceUtilizationPercent, utilization.isEmpty ? 0 : utilization.reduce(0, +) / utilization.count))
        values.append((Metric.windowPlaced, placed ? 1 : 0))
        for (metric, value) in values {
            benchmark.measurement(metric, value)
        }
    } catch {
        await player.finish()
        throw error
    }
    await player.finish()
    // Let the decoder service exit before the next player starts.
    try await Task.sleep(for: .seconds(2))
    if let failure = Environment.failure(display: true, audio: true) {
        benchmark.error(failure)
    }
}
