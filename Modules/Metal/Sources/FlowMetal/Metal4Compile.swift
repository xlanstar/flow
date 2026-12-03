import Dispatch

/// Runs synchronous `MTL4Compiler` calls off the cooperative pool (docs/architecture/rendering.md#displayruntime).
public enum Metal4Compile {
    /// Runs `body`, which may block on the Metal compiler, on a GCD global queue at the caller's priority, and awaits
    /// it.
    ///
    /// Not the compiler's `completionHandler:` API: launched through LaunchServices, its request reads a hash key on a
    /// stack frame that has returned by the time the request is sent, and the process crashes in
    /// `MTLHashKey::getHashTools` (macOS 26).
    public static func run<T: Sendable, E: Error>(_ body: @escaping @Sendable () throws(E) -> T) async throws(E) -> T {
        let qos = DispatchQoS.QoSClass(rawValue: qos_class_t(UInt32(Task.currentPriority.rawValue))) ?? .default
        let result: Result<T, E> = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: qos).async {
                continuation.resume(returning: Result { () throws(E) -> T in try body() })
            }
        }
        return try result.get()
    }
}
