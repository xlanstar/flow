import FlowSampling
import MallocCounter

/// Heap allocations per thread name, counted in a window after the measured one (docs/benchmark.md#memory).
struct Allocations {
    /// One entry per `Scenario.engineThreads` name.
    var counts: [String: UInt64] = [:]
    var frames: UInt64 = 0

    /// The hook adds ~7% instructions per frame, so this window is separate from the measured one.
    static let duration: Duration = .seconds(3)

    /// Runs `workload` for `duration`, counting allocations on the threads of `end` named in `names`. Threads that
    /// start inside the window count nothing. `start` and `end` bound the measured window: if no tracked thread ran in
    /// it, as while paused or ended, none allocated, so the window is skipped and counts are 0.
    static func measure(
        _ workload: PlayerWorkload, from start: [ThreadUsage], to end: [ThreadUsage], names: [String]
    ) async throws -> Allocations {
        let tracked = end.filter { names.contains($0.name) }
        guard !tracked.isEmpty else { return Allocations() }
        let zero = Dictionary(uniqueKeysWithValues: names.map { ($0, UInt64(0)) })
        let before = Dictionary(start.map { ($0.id, $0.cpuTimeNanoseconds) }, uniquingKeysWith: { first, _ in first })
        // Thread CPU time has nanosecond resolution: a thread that allocated cannot read an unchanged time.
        if tracked.allSatisfy({ before[$0.id] == $0.cpuTimeNanoseconds }) {
            return Allocations(counts: zero)
        }
        var ids = tracked.map(\.id)
        guard malloc_counter_start(&ids, Int32(ids.count)) == 0 else {
            throw PlaybackError.workload("malloc counter: \(ids.count) threads, or malloc_logger in use (MallocStackLogging)")
        }
        let first = await workload.sample().frames
        do {
            try await workload.run(for: duration)
        } catch {
            malloc_counter_stop()
            throw error
        }
        malloc_counter_stop()
        let last = await workload.sample().frames

        var result = Allocations(counts: zero, frames: last &- first)
        for (index, thread) in tracked.enumerated() {
            result.counts[thread.name, default: 0] += malloc_counter_count(Int32(index))
        }
        return result
    }
}
