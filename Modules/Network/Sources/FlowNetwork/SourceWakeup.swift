import Darwin
import Synchronization

/// Lets the thread reading an `HTTPSource` sleep until URLSession's delegate queue delivers, `cancel()` is called, or a
/// retry's delay passes (docs/architecture/engine.md#thread-classes: a wait, not a lock).
///
/// A Mach semaphore, as the engine's `Wakeup`, plus a deadline: `signal` is wait-free and makes a syscall only when the
/// reader is asleep.
final class SourceWakeup: Sendable {
    private let semaphore: semaphore_t
    private let waiting = Atomic<Bool>(false)

    init() {
        var semaphore = semaphore_t()
        let result = semaphore_create(mach_task_self_, &semaphore, SYNC_POLICY_FIFO, 0)
        precondition(result == KERN_SUCCESS, "semaphore_create failed: \(result)")
        self.semaphore = semaphore
    }

    deinit {
        semaphore_destroy(mach_task_self_, semaphore)
    }

    /// The reader only. Returns once `ready()` is true, or `false` once `seconds` pass first; `ready` reads state that
    /// signalers change before `signal()`.
    @discardableResult
    func wait(seconds: Double = .infinity, until ready: () -> Bool) -> Bool {
        let deadline = seconds.isFinite ? ContinuousClock.now + .seconds(seconds) : nil
        while !ready() {
            waiting.store(true, ordering: .sequentiallyConsistent)
            // Pairs with the fence in `signal`: either we see the change, or the signaler sees `waiting`.
            atomicMemoryFence(ordering: .sequentiallyConsistent)
            if ready() {
                waiting.store(false, ordering: .relaxed)
                return true
            }
            if let deadline {
                let left = ContinuousClock.now.duration(to: deadline)
                guard left > .zero else {
                    waiting.store(false, ordering: .relaxed)
                    return false
                }
                let (seconds, attoseconds) = left.components
                _ = semaphore_timedwait(
                    semaphore,
                    mach_timespec_t(tv_sec: UInt32(clamping: seconds), tv_nsec: clock_res_t(attoseconds / 1_000_000_000))
                )
            } else {
                // Spurious returns (KERN_ABORTED, leftover counts) just check again.
                _ = semaphore_wait(semaphore)
            }
        }
        return true
    }

    /// Any thread. Call after changing state the reader checks.
    func signal() {
        atomicMemoryFence(ordering: .sequentiallyConsistent)
        if waiting.load(ordering: .relaxed), waiting.exchange(false, ordering: .sequentiallyConsistent) {
            semaphore_signal(semaphore)
        }
    }
}
