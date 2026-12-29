import Foundation
import Synchronization

/// Data-plane thread owned by the engine (docs/architecture/engine.md#thread-model); runs `body` once and can be awaited.
// @unchecked: `Thread` is not marked Sendable; it is configured in `init` and only `start()`ed afterwards.
final class DataThread: @unchecked Sendable {
    private enum State {
        /// Tasks waiting in `join`.
        case running([CheckedContinuation<Void, Never>])
        case finished
    }

    private final class Box: Sendable {
        // Lifecycle only: touched once at exit and once by `join`, never on the processing path.
        let state = Mutex<State>(.running([]))
        /// Kernel thread id (`pthread_threadid_np`); 0 until the thread starts.
        let threadID = Atomic<UInt64>(0)
    }

    private let box = Box()
    private let thread: Thread

    init(name: String, qualityOfService: QualityOfService, body: @escaping @Sendable () -> Void) {
        let box = box
        thread = Thread {
            var id: UInt64 = 0
            pthread_threadid_np(nil, &id)
            box.threadID.store(id, ordering: .releasing)
            body()
            let joiners = box.state.withLock { state in
                defer { state = .finished }
                if case .running(let joiners) = state { return joiners }
                return []
            }
            for joiner in joiners { joiner.resume() }
        }
        thread.name = name
        thread.qualityOfService = qualityOfService
    }

    func start() {
        thread.start()
    }

    /// Kernel thread id, for per-thread CPU sampling (`ThreadSampler`); `nil` until the thread runs.
    var threadID: UInt64? {
        let id = box.threadID.load(ordering: .acquiring)
        return id == 0 ? nil : id
    }

    /// Returns after `body` has returned; several tasks may wait at once (e.g. a decoder fallback and an unload).
    func join() async {
        await withCheckedContinuation { continuation in
            let finished = box.state.withLock { state in
                guard case .running(var joiners) = state else { return true }
                joiners.append(continuation)
                state = .running(joiners)
                return false
            }
            if finished { continuation.resume() }
        }
    }
}
