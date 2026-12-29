import Benchmark
import BenchmarkSupport
import Darwin
import FlowDiagnostics
import FlowEngine
@_spi(Benchmark) import FlowMetal
import FlowPlayerAPI
import FlowSampling
import Metal

/// Process, thread, memory, counter, and workload state at one point in time.
struct Snapshot {
    var process: ProcessUsage
    var memory: MemoryUsage
    /// Footprint tagged graphics (`ledger_tag_graphics_footprint`): GPU driver memory and Metal resources.
    var graphicsFootprint: UInt64
    var metalAllocated: UInt64
    var threads: [ThreadUsage]
    var counters: CounterSnapshot
    var external: [String: [ProcessUsage]]
    var workload: WorkloadSample

    /// Allocates; take outside the measured window.
    static func take(externalProcesses: [String], workload: WorkloadSample) throws(PlaybackError) -> Snapshot {
        do throws(SamplerError) {
            var external: [String: [ProcessUsage]] = [:]
            for name in externalProcesses {
                // A process may exit between listing and sampling; skip it.
                external[name] = ExternalProcesses.pids(named: name).compactMap { try? ProcessSampler.sample(pid: $0) }
            }
            return try Snapshot(
                process: ProcessSampler.sample(),
                memory: MemorySampler.sample(),
                graphicsFootprint: GraphicsMemory.footprint(),
                metalAllocated: UInt64(GraphicsMemory.device?.currentAllocatedSize ?? 0),
                threads: ThreadSampler.sample(),
                counters: FlowMetrics.snapshot(),
                external: external,
                workload: workload
            )
        } catch {
            throw .sampler(error)
        }
    }
}

/// Other processes that work for this one, e.g. the `VTDecoderXPCService` instance serving our decode sessions.
enum ExternalProcesses {
    /// Instances that existed when this benchmark process started; they serve other apps (one per client process).
    nonisolated(unsafe) static var preexisting: Set<Int32> = []

    /// Call from `Benchmark.setup`, before any workload starts.
    static func recordPreexisting(_ names: [String]) {
        preexisting = Set(names.flatMap(ProcessSampler.pids(named:)))
    }

    static func pids(named name: String) -> [Int32] {
        ProcessSampler.pids(named: name).filter { !preexisting.contains($0) }
    }
}

/// Graphics share of this process's footprint (docs/benchmark.md#memory).
enum GraphicsMemory {
    static let device = MTLCreateSystemDefaultDevice()

    static func footprint() throws(SamplerError) -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { throw .kern(result) }
        return UInt64(max(0, info.ledger_tag_graphics_footprint + info.ledger_tag_graphics_footprint_compressed))
    }
}

/// Rates over a measured window.
struct Window {
    let wallNanoseconds: Double
    let frames: UInt64

    var wallSeconds: Double { wallNanoseconds / 1e9 }

    func percentX100(_ cpuNanoseconds: UInt64) -> Int {
        Int((Double(cpuNanoseconds) / wallNanoseconds * 10_000).rounded())
    }

    func perSecondX100(_ count: UInt64) -> Int {
        Int((Double(count) / wallSeconds * 100).rounded())
    }

    func perFrame(_ count: UInt64) -> Int {
        frames > 0 ? Int(count / frames) : 0
    }

    func milliwatts(_ energyNj: UInt64) -> Int {
        Int((Double(energyNj) / 1e6 / wallSeconds).rounded())
    }
}

extension ProcessUsage {
    /// Share of CPU time on performance cores, percent.
    var performanceCorePercent: Int {
        cpuTimeNanoseconds > 0 ? Int((Double(performanceCoreTimeNanoseconds) / Double(cpuTimeNanoseconds) * 100).rounded()) : 0
    }
}

/// Reduces two snapshots around a measured window, and the allocation window after it, to custom metric values.
func measurements(
    from start: Snapshot, to end: Snapshot, presentations: [PresentationRecorder.Sample], allocations: Allocations,
    refreshRate: Double
) -> [(BenchmarkMetric, Int)] {
    typealias Metric = PlaybackMetrics
    let process = end.process.delta(since: start.process)
    let frames = end.workload.frames &- start.workload.frames
    let window = Window(wallNanoseconds: Double(process.timestampNanoseconds), frames: frames)

    var result: [(BenchmarkMetric, Int)] = [
        (Metric.cpuPercentX100, window.percentX100(process.cpuTimeNanoseconds)),
        (Metric.frames, Int(frames)),
        (Metric.fpsX100, Int((Double(frames) / window.wallSeconds * 100).rounded())),
        (Metric.instructionsPerFrame, window.perFrame(process.instructions)),
        (Metric.cyclesPerFrame, window.perFrame(process.cycles)),
        (Metric.performanceCorePercent, process.performanceCorePercent),
        (Metric.pkgIdleWakeupsPerSecondX100, window.perSecondX100(process.pkgIdleWakeups)),
        (Metric.interruptWakeupsPerSecondX100, window.perSecondX100(process.interruptWakeups)),
        (Metric.powerMilliwatts, window.milliwatts(process.energyNj)),
    ]
    result += memory(end)

    let counters = end.counters - start.counters
    result += FlowMetrics.Counter.allCases.map { (Metric.counter($0), Int(counters[$0])) }

    // Threads that started inside the window count from 0; threads that exited are lost.
    let before = Dictionary(start.threads.map { ($0.id, $0.cpuTimeNanoseconds) }, uniquingKeysWith: { first, _ in first })
    var threadCPU = Dictionary(uniqueKeysWithValues: (Scenario.engineThreads + ["other"]).map { ($0, UInt64(0)) })
    var engineCPU: UInt64 = 0
    for thread in end.threads {
        let delta = thread.cpuTimeNanoseconds &- (before[thread.id] ?? 0)
        threadCPU[Scenario.engineThreads.contains(thread.name) ? thread.name : "other", default: 0] += delta
        if Scenario.engineThreads.contains(thread.name) { engineCPU += delta }
    }
    result += threadCPU.map { (Metric.threadCPU($0.key), window.percentX100($0.value)) }
    result += allocations.counts.map { (Metric.threadMallocs($0.key), Int($0.value)) }
    result += external(from: start, to: end, process: process, window: window)
    result += vtDecoderInstances(from: start, to: end)

    if let first = start.workload.player, let last = end.workload.player {
        let engineMallocs = allocations.counts.filter { Scenario.engineThreads.contains($0.key) }.values.reduce(0, +)
        let perFrame = allocations.frames > 0 ? engineMallocs / allocations.frames : 0
        result.append((Metric.engineThreadsCPUMicroseconds, Int(engineCPU / 1000)))
        result += [(Metric.engineThreadsMallocs, Int(engineMallocs)), (Metric.engineThreadsMallocsPerFrame, Int(perFrame))]
        result += player(from: first, to: last, presentations: presentations, refreshRate: refreshRate)
    }
    return result
}

/// `Scenario.externalProcesses`, each summed over its instances, and totals with this process.
func external(
    from start: Snapshot, to end: Snapshot, process: ProcessUsage, window: Window
) -> [(BenchmarkMetric, Int)] {
    typealias Metric = PlaybackMetrics
    var result: [(BenchmarkMetric, Int)] = []
    var total = process
    for name in Scenario.externalProcesses {
        let earlier = start.external[name] ?? []
        var usage = ProcessUsage(
            pid: 0, timestampNanoseconds: 0, startNanoseconds: 0, userTimeNanoseconds: 0, systemTimeNanoseconds: 0, performanceCoreTimeNanoseconds: 0,
            instructions: 0, cycles: 0, pkgIdleWakeups: 0, interruptWakeups: 0, energyNj: 0, physFootprint: 0, physFootprintPeak: 0
        )
        for sample in end.external[name] ?? [] {
            // An instance that started inside the window counts from 0.
            let delta = earlier.first { $0.pid == sample.pid }.map(sample.delta) ?? sample
            usage.userTimeNanoseconds += delta.userTimeNanoseconds
            usage.systemTimeNanoseconds += delta.systemTimeNanoseconds
            usage.performanceCoreTimeNanoseconds += delta.performanceCoreTimeNanoseconds
            usage.instructions += delta.instructions
            usage.energyNj += delta.energyNj
            usage.physFootprint += sample.physFootprint
        }
        total.userTimeNanoseconds += usage.userTimeNanoseconds
        total.systemTimeNanoseconds += usage.systemTimeNanoseconds
        total.instructions += usage.instructions
        total.energyNj += usage.energyNj
        // Same order as `PlaybackMetrics.external`.
        result += zip(Metric.external(name), [
            window.percentX100(usage.cpuTimeNanoseconds), Int(usage.physFootprint), window.perFrame(usage.instructions),
            usage.performanceCorePercent, window.milliwatts(usage.energyNj),
        ]).map { ($0, $1) }
    }
    return result + [
        (Metric.totalCPUPercentX100, window.percentX100(total.cpuTimeNanoseconds)),
        (Metric.totalInstructionsPerFrame, window.perFrame(total.instructions)),
        (Metric.totalPowerMilliwatts, window.milliwatts(total.energyNj)),
    ]
}

/// Counted `VTDecoderXPCService` instances (`ExternalProcesses`) and when they started, relative to this worker's start,
/// so `totalCPUPercentX100` can be traced to Flow's instance or another client's.
func vtDecoderInstances(from start: Snapshot, to end: Snapshot) -> [(BenchmarkMetric, Int)] {
    typealias Metric = PlaybackMetrics
    let name = "VTDecoderXPCService"
    let worker = start.process.startNanoseconds
    func milliseconds(since origin: UInt64, _ time: UInt64) -> Int { Int(Int64(bitPattern: time &- origin) / 1_000_000) }

    // Snapshots miss an instance that starts and exits inside the window; `external` misses its CPU time too.
    let alive = [start, end].map { $0.external[name] ?? [] }
    let starts = Dictionary(alive.joined().map { ($0.pid, $0.startNanoseconds) }, uniquingKeysWith: { first, _ in first })
    // 0 = none: package-benchmark drops negative values, and a counted instance starts after the worker.
    let offsets = starts.values.map { milliseconds(since: worker, $0) }
    return [
        (Metric.windowStartMilliseconds, milliseconds(since: worker, start.process.timestampNanoseconds)),
        (Metric.vtDecoderInstances, alive.map(\.count).max() ?? 0),
        (Metric.vtDecoderFirstStartMilliseconds, offsets.min() ?? 0),
        (Metric.vtDecoderLastStartMilliseconds, offsets.max() ?? 0),
    ]
}

/// Footprint at the end of the window; graphics split out because the GPU driver's share depends on GPU activity.
func memory(_ snapshot: Snapshot) -> [(BenchmarkMetric, Int)] {
    typealias Metric = PlaybackMetrics
    let footprint = snapshot.memory.physFootprint
    return [
        (Metric.physFootprintBytes, Int(footprint)),
        (Metric.physFootprintPeakBytes, Int(snapshot.memory.physFootprintPeak)),
        (Metric.graphicsFootprintBytes, Int(snapshot.graphicsFootprint)),
        (Metric.nonGraphicsFootprintBytes, Int(footprint - min(footprint, snapshot.graphicsFootprint))),
        (Metric.metalAllocatedBytes, Int(snapshot.metalAllocated)),
        (Metric.displayAsleep, Environment.displayAsleep ? 1 : 0),
        (Metric.screenLocked, Environment.screenLocked ? 1 : 0),
    ]
}

private func player(
    from start: PlayerSample, to end: PlayerSample, presentations: [PresentationRecorder.Sample], refreshRate: Double
) -> [(BenchmarkMetric, Int)] {
    typealias Metric = PlaybackMetrics
    let submitted = end.display.framesSubmitted &- start.display.framesSubmitted
    let passes = end.display.passesEncoded &- start.display.passesEncoded
    let redrawn = end.display.framesRedrawn &- start.display.framesRedrawn
    let expectedPasses = (submitted - redrawn) * UInt64(end.planPassCount) + redrawn * UInt64(end.planRedrawPassCount)

    let gpu = presentations.map(\.gpuNanoseconds).sorted()
    // A display shows a frame at its vsync's presentation time, or at the first refresh after the GPU finishes if late.
    let refreshNanoseconds = UInt64(1e9 / refreshRate)
    func shown(_ sample: PresentationRecorder.Sample) -> UInt64 {
        guard sample.presentedNanoseconds > sample.expectedNanoseconds else { return sample.expectedNanoseconds }
        let late = sample.presentedNanoseconds - sample.expectedNanoseconds
        return sample.expectedNanoseconds + (late + refreshNanoseconds - 1) / refreshNanoseconds * refreshNanoseconds
    }
    // Distance of each display interval from the content interval rounded to whole refreshes, for consecutive frames
    // of one generation; 0 for perfect pacing, including 3:2 cadence (24p on 60 Hz alternates 2 and 3 refreshes).
    var deviations: [UInt64] = []
    for (previous, current) in zip(presentations, presentations.dropFirst())
        where current.generation == previous.generation && current.ptsNanoseconds > previous.ptsNanoseconds {
        let interval = Int64(bitPattern: shown(current) &- shown(previous))
        let content = UInt64(current.ptsNanoseconds - previous.ptsNanoseconds)
        let shorter = Int64(content / refreshNanoseconds * refreshNanoseconds)
        let longer = Int64((content + refreshNanoseconds - 1) / refreshNanoseconds * refreshNanoseconds)
        deviations.append(min((interval - shorter).magnitude, (interval - longer).magnitude))
    }
    deviations.sort()
    let intervals = displayIntervals(presentations, shown: shown)

    return [
        (Metric.gpuTimeNanosecondsP50, Int(percentile(gpu, 0.5))),
        (Metric.gpuTimeNanosecondsP95, Int(percentile(gpu, 0.95))),
        (Metric.passCount, end.display.lastPassCount),
        (Metric.passCountMismatch, Int(max(passes, expectedPasses) - min(passes, expectedPasses))),
        (Metric.surfaceMismatches, Int(end.display.surfaceMismatches &- start.display.surfaceMismatches)),
        (Metric.framesDropped, Int(end.playback.framesDropped &- start.playback.framesDropped)),
        (Metric.framesLate, Int(end.playback.framesLate &- start.playback.framesLate)),
        (Metric.framesOverflowed, Int(end.playback.framesOverflowed &- start.playback.framesOverflowed)),
        (Metric.presentJitterMicrosecondsP95, Int(percentile(deviations, 0.95) / 1000)),
        (Metric.cadenceBreaks, cadenceBreaks(intervals, refreshNanoseconds: refreshNanoseconds)),
        (Metric.vsyncs, Int(end.presenter.vsyncs &- start.presenter.vsyncs)),
        (Metric.decodedSurfaces, end.display.decodedSurfaces),
        (Metric.decodedSurfaceBytes, end.display.decodedSurfaceBytes),
        (Metric.decodedSurfacesPeak, end.display.maxDecodedSurfaces),
    ]
}

/// Consecutive presentations of one generation: how far apart their PTSs are, and how long the first was shown.
struct DisplayInterval {
    var content: UInt64
    var shown: Int64
}

/// The intervals between consecutive frames of one generation in `presentations`, each frame from its first
/// presentation: a redraw, e.g. for a subtitle cue, presents a frame again. `shown`: when a presentation appeared.
func displayIntervals(
    _ presentations: [PresentationRecorder.Sample], shown: (PresentationRecorder.Sample) -> UInt64
) -> [DisplayInterval] {
    let firsts = presentations.reduce(into: [PresentationRecorder.Sample]()) { firsts, sample in
        if firsts.last.map({ $0.generation != sample.generation || $0.ptsNanoseconds != sample.ptsNanoseconds }) ?? true {
            firsts.append(sample)
        }
    }
    return zip(firsts, firsts.dropFirst())
        .filter { $1.generation == $0.generation && $1.ptsNanoseconds > $0.ptsNanoseconds }
        .map { DisplayInterval(content: UInt64($1.ptsNanoseconds - $0.ptsNanoseconds), shown: Int64(bitPattern: shown($1) &- shown($0))) }
}

/// Intervals that break the cadence the content has on the display (docs/benchmark.md#pause-first-frame-and-pacing): p/q refreshes
/// per frame, q ∈ {1, 2}, within 1% of the frame rate, as display-resample plans it. Each frame shows ⌊p/q⌋ or ⌈p/q⌉
/// refreshes and every q in a row sum to p (3, 2, 3, 2 for 2.5), so a repeated or skipped frame counts, unlike in
/// `presentJitterMicrosecondsP95`. 0 when no cadence fits.
func cadenceBreaks(_ intervals: [DisplayInterval], refreshNanoseconds: UInt64) -> Int {
    let contents = intervals.map(\.content).sorted()
    guard !contents.isEmpty else { return 0 }
    let frame = Double(contents[contents.count / 2])
    let refreshesPerFrame = frame / Double(refreshNanoseconds)
    let cadence = (1...2).lazy
        .map { (refreshes: (Double($0) * refreshesPerFrame).rounded(), frames: $0) }
        .first { $0.refreshes >= Double($0.frames) && abs($0.refreshes / Double($0.frames) / refreshesPerFrame - 1) <= 0.01 }
    guard let cadence else { return 0 }
    let refreshes = Int(cadence.refreshes), frames = cadence.frames
    let allowed = Set([refreshes / frames, (refreshes + frames - 1) / frames])

    var breaks = 0
    var previous: Int?
    for interval in intervals {
        let shown = Int((Double(interval.shown) / Double(refreshNanoseconds)).rounded())
        // A dropped frame, or a refresh count off the cadence, breaks it; the pair check starts again after either.
        guard abs(Double(interval.content) / frame - 1) < 0.5, allowed.contains(shown) else {
            breaks += 1
            previous = nil
            continue
        }
        if frames == 2, let previous, previous + shown != refreshes { breaks += 1 }
        previous = shown
    }
    return breaks
}

/// Nearest-rank percentile of sorted values; 0 when empty.
func percentile(_ sorted: [UInt64], _ fraction: Double) -> UInt64 {
    guard !sorted.isEmpty else { return 0 }
    let rank = Int((fraction * Double(sorted.count)).rounded(.up)) - 1
    return sorted[min(max(rank, 0), sorted.count - 1)]
}
