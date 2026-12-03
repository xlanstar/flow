import Dispatch

/// Runs `body`, which may block (I/O, IPC, a module's `make`), on a GCD global queue at the caller's priority and
/// awaits it. Swift's cooperative pool has one thread per core: each one blocked there holds up every task in the
/// process, and with a few blocked on a machine of few cores, none runs. Not a shared serial queue: one media's stalled
/// call must not hold up another's.
func offPool<Value, Failure: Error>(
    _ body: sending @escaping () throws(Failure) -> sending Value
) async throws(Failure) -> sending Value {
    let qos = DispatchQoS.QoSClass(rawValue: qos_class_t(UInt32(Task.currentPriority.rawValue))) ?? .default
    let handoff = Handoff(body: body)
    let result: Result<Value, Failure> = await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: qos).async {
            continuation.resume(returning: Result { () throws(Failure) -> Value in try handoff.body() })
        }
    }
    return try result.get()
}

/// `body` is `sending`, so the queue's thread is its only user, once, while the caller awaits.
private struct Handoff<Body>: @unchecked Sendable {
    let body: Body
}
