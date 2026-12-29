import Benchmark
import Foundation
import Synchronization

// Frame Graph wake-up: at FrameQueue low water the Render thread resumes the task that fills the queue, once per batch,
// and must neither allocate nor block (docs/architecture/engine.md#thread-classes). One resume from a thread outside Swift's
// cooperative pool, with the waiter suspended and the pool idle, as between batches; the waiter's own wake-up comes after.
func continuationBenchmarks() {
    continuationResumeBenchmark("CheckedContinuation.resume") { slot in
        await withCheckedContinuation { slot.publish($0) }
    }
    continuationResumeBenchmark("UnsafeContinuation.resume") { slot in
        await withUnsafeContinuation { slot.publish($0) }
    }
}

private func continuationResumeBenchmark<Continuation: Resumable>(
    _ name: String,
    suspend: @escaping @Sendable (ContinuationSlot<Continuation>) async -> Void
) {
    // One resume per sample, so each finds the pool idle; it requests a pool thread from the kernel.
    Benchmark(name, configuration: hotPathConfiguration(.one, instructionsPercent: 2)) { benchmark in
        let slot = ContinuationSlot<Continuation>()
        Task.detached { await suspend(slot) }
        let continuation = slot.take()
        renderThread.run {
            benchmark.startMeasurement()
            continuation.resume()
            benchmark.stopMeasurement()
        }
    }
}

private protocol Resumable: Sendable {
    func resume()
}

extension CheckedContinuation: Resumable where T == Void, E == Never {}
extension UnsafeContinuation: Resumable where T == Void, E == Never {}

/// Hands a suspended task's continuation to the benchmark.
private final class ContinuationSlot<Continuation: Sendable>: Sendable {
    private let continuation = Mutex<Continuation?>(nil)

    func publish(_ continuation: Continuation) {
        self.continuation.withLock { $0 = continuation }
    }

    /// Waits for the continuation, then 1 ms more, so its task has finished suspending and the pool's threads parked.
    func take() -> Continuation {
        while true {
            if let taken = continuation.withLock({ $0.take() }) {
                usleep(1000)
                return taken
            }
            usleep(100)
        }
    }
}

private let renderThread = ForeignThread(name: "Render")

/// A thread outside Swift's cooperative pool, like the Render thread (the display link's).
// @unchecked Sendable: `job` is set before `start.signal()` and cleared after `done.wait()`, so the thread reads it only
// while `run` waits.
private final class ForeignThread: @unchecked Sendable {
    private let start = DispatchSemaphore(value: 0)
    private let done = DispatchSemaphore(value: 0)
    private var job: (() -> Void)?

    init(name: String) {
        let thread = Thread { [self] in
            while true {
                start.wait()
                job?()
                done.signal()
            }
        }
        thread.name = name
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// Runs `body` on the thread and waits for it.
    func run(_ body: () -> Void) {
        withoutActuallyEscaping(body) { body in
            job = body
            start.signal()
            done.wait()
            job = nil
        }
    }
}
