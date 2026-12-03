public import Synchronization

/// Lets one task suspend until another thread changes a condition it watches; `Wakeup` for the Frame Graph's tasks.
///
/// `signal` is wait-free and resumes an `UnsafeContinuation`, which neither allocates nor blocks, so the Render thread may
/// call it (docs/architecture/rendering.md#frame-graph).
// @unchecked Sendable: the waiter writes `continuation` before publishing `waiting`; only the one that takes `waiting`
// back reads it.
@usableFromInline
final class TaskWakeup: @unchecked Sendable {
    @usableFromInline let waiting = Atomic<Bool>(false)
    private var continuation: UnsafeContinuation<Void, Never>?

    init() {}

    /// One task at a time. Returns once `ready()` is true or the task is cancelled; `ready` must read state that
    /// signalers change before `signal()`, and may run several times.
    func wait(until ready: () -> Bool) async {
        await withTaskCancellationHandler {
            while !ready(), !Task.isCancelled {
                await withUnsafeContinuation { (continuation: UnsafeContinuation<Void, Never>) in
                    self.continuation = continuation
                    waiting.store(true, ordering: .sequentiallyConsistent)
                    // Pairs with the fence in `signal`: either we see the change, or the signaler sees `waiting`.
                    atomicMemoryFence(ordering: .sequentiallyConsistent)
                    if ready() || Task.isCancelled { wakeWaiter() }
                }
            }
        } onCancel: {
            signal()
        }
    }

    /// Whether the waiter is suspended or about to be, i.e. no `signal` reached it since; for tests.
    var hasWaiter: Bool { waiting.load(ordering: .sequentiallyConsistent) }

    /// Any thread. Call after changing state the waiter checks.
    @inlinable
    @inline(__always)
    func signal() {
        atomicMemoryFence(ordering: .sequentiallyConsistent)
        if waiting.load(ordering: .relaxed) { wakeWaiter() }
    }

    /// Any thread. Like `signal()`, but resumes the waiter only if `condition`, read after the fence, holds.
    @inlinable
    @inline(__always)
    func signal(when condition: () -> Bool) {
        atomicMemoryFence(ordering: .sequentiallyConsistent)
        if waiting.load(ordering: .relaxed), condition() { wakeWaiter() }
    }

    /// The waiter is suspended or about to be: the first to take `waiting` back resumes it.
    @usableFromInline
    func wakeWaiter() {
        guard waiting.exchange(false, ordering: .acquiringAndReleasing), let continuation else { return }
        continuation.resume()
    }
}

extension TaskWakeup: ConsumerWakeup {
    /// Only when the ring was empty, as `Wakeup` does.
    @inlinable
    func didPush(count: () -> Int) {
        signal { count() <= 1 }
    }
}
