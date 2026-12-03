import Darwin

/// Cumulative CPU time of one thread. Group by `name` to attribute cost to pipeline stages.
public struct ThreadUsage: Sendable, Codable, Hashable {
    /// System-wide unique id (`pthread_threadid_np`).
    public var id: UInt64
    /// `pthread_setname_np` name; empty if unnamed.
    public var name: String
    public var userTimeNanoseconds: UInt64
    public var systemTimeNanoseconds: UInt64

    public init(id: UInt64, name: String, userTimeNanoseconds: UInt64, systemTimeNanoseconds: UInt64) {
        self.id = id
        self.name = name
        self.userTimeNanoseconds = userTimeNanoseconds
        self.systemTimeNanoseconds = systemTimeNanoseconds
    }

    /// CPU time (user + system).
    public var cpuTimeNanoseconds: UInt64 { userTimeNanoseconds + systemTimeNanoseconds }
}

/// Samples this process's threads. Allocates; do not call on hot paths.
public enum ThreadSampler {
    public static func sample() throws(SamplerError) -> [ThreadUsage] {
        let task = mach_task_self_
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        let result = task_threads(task, &list, &count)
        guard result == KERN_SUCCESS, let list else { throw .kern(result) }
        defer {
            for index in 0..<Int(count) {
                mach_port_deallocate(task, list[index])
            }
            vm_deallocate(
                task,
                vm_address_t(UInt(bitPattern: list)),
                vm_size_t(Int(count) * MemoryLayout<thread_act_t>.stride)
            )
        }
        var threads: [ThreadUsage] = []
        threads.reserveCapacity(Int(count))
        for index in 0..<Int(count) {
            // Threads may exit between task_threads and thread_info; skip them.
            if let usage = usage(of: list[index]) {
                threads.append(usage)
            }
        }
        return threads
    }

    private static func usage(of thread: thread_act_t) -> ThreadUsage? {
        var extended = thread_extended_info_data_t()
        guard info(thread, THREAD_EXTENDED_INFO, &extended) else { return nil }
        var identifier = thread_identifier_info_data_t()
        guard info(thread, THREAD_IDENTIFIER_INFO, &identifier) else { return nil }
        let name = withUnsafeBytes(of: extended.pth_name) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        return ThreadUsage(
            id: identifier.thread_id,
            name: name,
            userTimeNanoseconds: extended.pth_user_time,
            systemTimeNanoseconds: extended.pth_system_time
        )
    }

    private static func info<Info>(_ thread: thread_act_t, _ flavor: Int32, _ value: inout Info) -> Bool {
        var count = mach_msg_type_number_t(MemoryLayout<Info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &value) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_info(thread, thread_flavor_t(flavor), $0, &count)
            }
        }
        return result == KERN_SUCCESS
    }
}
