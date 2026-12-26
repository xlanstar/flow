import FlowModuleAPI
import Metal
import Synchronization

/// The GPU time of each pass of one pipeline whose plan runs nodes (`DisplayConnection.passTimes(for:)`,
/// docs/architecture/rendering.md#displayruntime): a timed frame writes a timestamp before its first pass and after each
/// into a `MTL4CounterHeap`, resolved on the CPU in the frame's feedback handler. Timing costs the Render thread about 3
/// allocations per frame, so `GPUTimingSampler.timesPasses` picks the frames; one is timed at a time, so the heap needs
/// one frame's entries.
///
/// `shouldTime` and `begin` on the Render thread, lock-free; `complete` on Metal feedback threads and `times` on any
/// thread share the times under a lock.
// @unchecked Sendable: `heap` is not Sendable; the GPU writes it and `complete` reads it one timed frame at a time
// (`pending`), the rest is immutable, atomic, or locked.
final class DisplayPassTimer: @unchecked Sendable {
    /// A pass's times since the pipeline was made.
    private struct Pass {
        var frames: UInt64 = 0
        var time: UInt64 = 0
        /// The latest `DisplayPassTime.recentFrames` times, a ring from `next`.
        var recent = [UInt64](repeating: 0, count: DisplayPassTime.recentFrames)
        var next = 0

        mutating func record(_ nanoseconds: UInt64) {
            frames += 1
            time &+= nanoseconds
            recent[next] = nanoseconds
            next = (next + 1) % recent.count
        }

        var recentMinimum: UInt64 {
            frames < UInt64(recent.count) ? 0 : recent.min() ?? 0
        }
    }

    /// The times of all passes, and whether to time the next frame too.
    struct Recorded {
        private var passes: [Pass]
        /// Timed frames in a row, up to the latest, whose passes together ran past the frame's limit.
        private var overruns = 0

        init(passCount: Int) { passes = [Pass](repeating: Pass(), count: passCount) }

        /// A timed frame, `time` giving the nanoseconds of each pass: returns whether its passes together ran past `limit`
        /// (0: none), in fewer than `DisplayPassTime.recentFrames` frames in a row.
        mutating func record(limit: UInt64, time: (Int) -> UInt64) -> Bool {
            var total: UInt64 = 0
            for index in passes.indices {
                let nanoseconds = time(index)
                passes[index].record(nanoseconds)
                total += nanoseconds
            }
            overruns = limit > 0 && total > limit ? overruns + 1 : 0
            return (1..<DisplayPassTime.recentFrames).contains(overruns)
        }

        var times: [DisplayPassTime] {
            passes.map { DisplayPassTime(frames: $0.frames, time: $0.time, recentMinimum: $0.recentMinimum) }
        }
    }

    let heap: any MTL4CounterHeap
    private let passCount: Int
    private let nanosecondsPerTick: Double
    private let recorded: Mutex<Recorded>
    /// A timed frame is in flight: its heap entries are not written again until it completes.
    private let pending = Atomic<Bool>(false)
    /// The pending frame's time beyond which it counts as overrunning.
    private let pendingLimit = Atomic<UInt64>(0)
    /// The passes of the latest timed frame together ran past its limit, in fewer than `DisplayPassTime.recentFrames`
    /// timed frames in a row: every frame is timed until they do not or that many did, so a slow node shows within a few
    /// frames rather than a few samples, also if it spreads its time over passes each within the limit, and a plan the
    /// core keeps (its limit may be longer, e.g. at a slower rate) goes back to one frame in `GPUTimingSampler.interval`.
    /// Starts so: a node that runs again shows at once if it is still too slow.
    private let overrunning = Atomic<Bool>(true)

    /// `nil` if the device makes no timestamp heap; the pipeline then times nothing.
    init?(passCount: Int, device: any MTLDevice) {
        let descriptor = MTL4CounterHeapDescriptor()
        descriptor.type = .timestamp
        descriptor.count = passCount + 1
        guard let heap = try? device.makeCounterHeap(descriptor: descriptor) else { return nil }
        heap.label = "Flow pass timestamps"
        // Entries never written resolve to 0 only once invalidated.
        heap.invalidateCounterRange(0..<(passCount + 1))
        self.heap = heap
        self.passCount = passCount
        nanosecondsPerTick = 1e9 / Double(max(device.queryTimestampFrequency(), 1))
        recorded = Mutex(Recorded(passCount: passCount))
    }

    /// A timed frame is in flight.
    var isTiming: Bool { pending.load(ordering: .acquiring) }

    /// Render thread: whether the commit of event value `frame` times each pass; never while a timed frame is in flight.
    func shouldTime(frame: UInt64, sampler: GPUTimingSampler) -> Bool {
        !isTiming && sampler.timesPasses(frame: frame, overrunning: overrunning.load(ordering: .relaxed))
    }

    /// Render thread, before committing a frame encoded with `heap`'s timestamps. `limit`: the time in nanoseconds
    /// beyond which the frame takes longer than it shows.
    func begin(limit: UInt64) {
        pendingLimit.store(limit, ordering: .relaxed)
        pending.store(true, ordering: .relaxed)
    }

    /// Metal feedback thread, once the timed frame completed: records each pass's time unless the frame failed.
    func complete(_ feedback: any MTL4CommitFeedback) {
        defer {
            // So an entry the next timed frame does not write resolves to 0 rather than to this frame's.
            heap.invalidateCounterRange(0..<(passCount + 1))
            // Releasing: the Render thread writes the heap again only after this read of it.
            pending.store(false, ordering: .releasing)
        }
        guard feedback.error == nil, let data = try? heap.resolveCounterRange(0..<(passCount + 1)) else { return }
        let entries = data.count / MemoryLayout<UInt64>.stride
        guard entries == passCount + 1 else { return }
        let limit = pendingLimit.load(ordering: .relaxed)
        var dense = false
        data.withUnsafeBytes { bytes in
            let stamps = bytes.bindMemory(to: UInt64.self)
            // An entry a frame never wrote resolves to 0.
            guard !stamps.contains(0) else { return }
            dense = recorded.withLock { recorded in
                recorded.record(limit: limit) { index in
                    let ticks = stamps[index + 1] >= stamps[index] ? stamps[index + 1] - stamps[index] : 0
                    return UInt64(Double(ticks) * nanosecondsPerTick)
                }
            }
        }
        overrunning.store(dense, ordering: .relaxed)
    }

    /// Any thread.
    var times: [DisplayPassTime] {
        recorded.withLock(\.times)
    }
}
