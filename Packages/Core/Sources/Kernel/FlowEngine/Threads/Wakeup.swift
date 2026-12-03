import Darwin
public import Synchronization

/// Lets one data-plane thread sleep until another thread changes a condition it watches.
///
/// Built on a Mach semaphore, not a lock or GCD. `signal` is wait-free and makes a syscall only when the
/// waiter is asleep, so the Render and Audio render threads may call it.
@usableFromInline
final class Wakeup: Sendable {
    private let semaphore: semaphore_t
    @usableFromInline let waiting = Atomic<Bool>(false)

    init() {
        var semaphore = semaphore_t()
        let result = semaphore_create(mach_task_self_, &semaphore, SYNC_POLICY_FIFO, 0)
        precondition(result == KERN_SUCCESS, "semaphore_create failed: \(result)")
        self.semaphore = semaphore
    }

    deinit {
        semaphore_destroy(mach_task_self_, semaphore)
    }

    /// Owner thread only. Returns once `ready()` is true; `ready` must read state that signalers change before `signal()`.
    /// `ready` may run several times, so it may only make idempotent updates to state of the owner thread (e.g. `Refill`).
    func wait(until ready: () -> Bool) {
        while !ready() {
            waiting.store(true, ordering: .sequentiallyConsistent)
            // Pairs with the fence in `signal`: either we see the change, or the signaler sees `waiting`.
            atomicMemoryFence(ordering: .sequentiallyConsistent)
            if ready() {
                waiting.store(false, ordering: .relaxed)
                return
            }
            // Spurious returns (KERN_ABORTED, leftover counts) just re-check.
            _ = semaphore_wait(semaphore)
        }
    }

    /// Whether the owner is asleep or about to sleep, i.e. no `signal` reached it since; for tests.
    var hasWaiter: Bool { waiting.load(ordering: .sequentiallyConsistent) }

    /// Any thread. Call after changing state the waiter checks.
    @inlinable
    @inline(__always)
    func signal() {
        atomicMemoryFence(ordering: .sequentiallyConsistent)
        if waiting.load(ordering: .relaxed) { wakeWaiter() }
    }

    /// Any thread. Like `signal()`, but wakes the waiter only if `condition`, read after the fence, holds; for producers
    /// that wake a consumer only on the transition it can be waiting for (a ring becoming non-empty).
    @inlinable
    @inline(__always)
    func signal(when condition: () -> Bool) {
        atomicMemoryFence(ordering: .sequentiallyConsistent)
        if waiting.load(ordering: .relaxed), condition() { wakeWaiter() }
    }

    /// The waiter is asleep or about to sleep: the first signaler since it started waiting posts the semaphore.
    @usableFromInline
    func wakeWaiter() {
        if waiting.exchange(false, ordering: .sequentiallyConsistent) { semaphore_signal(semaphore) }
    }
}
