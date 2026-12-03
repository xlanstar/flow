public import FlowMedia
import Synchronization

/// Virtual host clock advanced by tests: `now()` moves only on `advance` or `set`, which also wake sleepers whose
/// deadline passed, so waits on the clock take no real time.
public final class ManualHostClock: HostClock {
    private struct Sleeper {
        let deadline: HostTime
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct Sleepers {
        var waiting: [UInt64: Sleeper] = [:]
        /// Cancelled before their continuation was stored.
        var cancelled: Set<UInt64> = []
        var nextID: UInt64 = 0
    }

    private let nanoseconds: Atomic<UInt64>
    private let sleepers = Mutex(Sleepers())

    public init(_ start: HostTime = HostTime(nanoseconds: 1_000_000_000)) {
        nanoseconds = Atomic(start.nanoseconds)
    }

    public func now() -> HostTime {
        HostTime(nanoseconds: nanoseconds.load(ordering: .acquiring))
    }

    /// Tasks suspended in `sleep(until:)`.
    public var sleeperCount: Int {
        sleepers.withLock { $0.waiting.count }
    }

    public func advance(milliseconds: Double) {
        advance(nanoseconds: Int64(milliseconds * 1_000_000))
    }

    public func advance(nanoseconds delta: Int64) {
        set(now().advanced(by: delta))
    }

    public func set(_ time: HostTime) {
        nanoseconds.store(time.nanoseconds, ordering: .releasing)
        // After the store: a sleeper that registers now sees the new time itself.
        let due = sleepers.withLock { state in
            let ids = state.waiting.filter { $0.value.deadline <= time }.map(\.key)
            return ids.compactMap { state.waiting.removeValue(forKey: $0) }
        }
        for sleeper in due { sleeper.continuation.resume() }
    }

    public func sleep(until deadline: HostTime) async throws {
        let id = sleepers.withLock { state in
            state.nextID += 1
            return state.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let result: Result<Void, any Error>? = sleepers.withLock { state in
                    if state.cancelled.remove(id) != nil { return .failure(CancellationError()) }
                    if now() >= deadline { return .success(()) }
                    state.waiting[id] = Sleeper(deadline: deadline, continuation: continuation)
                    return nil
                }
                if let result { continuation.resume(with: result) }
            }
        } onCancel: {
            let sleeper = sleepers.withLock { state in
                let sleeper = state.waiting.removeValue(forKey: id)
                if sleeper == nil { state.cancelled.insert(id) }
                return sleeper
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }
}
