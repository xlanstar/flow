import Dispatch
import FlowDiagnostics
import FlowModuleAPI
import os
import Synchronization

/// Runs an `AudioOutput`'s lifecycle (`start`, `stop`, `updateFormat`) on `Flow.AudioControl`, never on the main actor:
/// they block on device IPC, and a Bluetooth `start` takes 150–310 ms (docs/architecture/engine.md#thread-model).
///
/// The control plane sets only the desired state and returns; each job brings the device to the latest one, so presses
/// made during a slow start collapse into at most one more transition. `setRate` and `flush` go to `output` directly.
// @unchecked: `output`'s lifecycle methods run only on `queue`; its other members may be used from any thread
// (`AudioOutput`). `state` is behind a mutex.
final class AudioOutputControl: @unchecked Sendable {
    let output: any AudioOutput
    // A queue, not an actor: a blocked job would hold a thread of the cooperative pool.
    private let queue = DispatchQueue(label: "Flow.AudioControl", qos: .userInitiated)

    private struct State {
        var wantsRunning = false
        /// While positive the output stays stopped (`suspend`).
        var suspensions = 0
        /// Counts requests; a failed start waits for the next one instead of retrying in a loop.
        var request: UInt64 = 0
        var failedRequest: UInt64?
        /// What the output is; changed only by `queue`.
        var running = false

        /// The state to move the output to, or `nil` if it is there.
        var pending: Bool? {
            let target = wantsRunning && suspensions == 0 && failedRequest != request
            return target == running ? nil : target
        }
    }

    private let state = Mutex(State())

    init(output: any AudioOutput) {
        self.output = output
    }

    /// Control plane; returns at once.
    func setRunning(_ running: Bool) {
        state.withLock { state in
            state.wantsRunning = running
            state.request &+= 1
        }
        queue.async { self.reconcile() }
    }

    /// Stops the output and keeps it stopped until `resume()`; returns `body`, run on the queue while it is stopped, and
    /// proof of the stop.
    nonisolated(nonsending) func suspend<Result: Sendable>(
        _ body: @escaping @Sendable (any AudioOutput) -> Result
    ) async -> (Result, OutputStopped) {
        state.withLock { $0.suspensions += 1 }
        let result = await withCheckedContinuation { continuation in
            queue.async {
                self.reconcile()
                continuation.resume(returning: body(self.output))
            }
        }
        return (result, OutputStopped())
    }

    /// Control plane; returns at once. Ends a `suspend`.
    func resume() {
        state.withLock { state in
            state.suspensions -= 1
            state.request &+= 1
        }
        queue.async { self.reconcile() }
    }

    /// Returns once the output is in the desired state, e.g. stopped before it is released.
    nonisolated(nonsending) func settle() async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.reconcile()
                continuation.resume()
            }
        }
    }

    private func reconcile() {
        while let target = state.withLock({ $0.pending }) {
            if target {
                do {
                    let interval = FlowSignpost.beginControl(FlowSignpost.audioStart)
                    do { try output.start() } catch {
                        FlowSignpost.endControl(FlowSignpost.audioStart, interval)
                        throw error
                    }
                    FlowSignpost.endControl(FlowSignpost.audioStart, interval)
                    state.withLock { $0.running = true }
                } catch {
                    FlowLog.audio.failure(.error, "audio output start failed", error)
                    state.withLock { $0.failedRequest = $0.request }
                }
            } else {
                output.stop()
                state.withLock { $0.running = false }
            }
        }
    }
}

/// Proof that an `AudioOutput` does not pull from its source: it has not started yet, or `AudioOutputControl.suspend`
/// holds it stopped until `resume()`.
struct OutputStopped: Sendable {
    fileprivate init() {}

    /// An output just made: `AudioOutputControl` starts it only on request.
    static let beforeFirstStart = OutputStopped()
}
