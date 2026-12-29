public import Darwin

/// This process's memory from `task_info(TASK_VM_INFO)`. Bytes.
public struct MemoryUsage: Sendable, Codable, Hashable {
    /// Includes IOSurfaces owned by the process (docs/benchmark.md#memory).
    public var physFootprint: UInt64
    /// Lifetime peak (`ledger_phys_footprint_peak`).
    public var physFootprintPeak: UInt64
    public var residentSize: UInt64

    public init(physFootprint: UInt64, physFootprintPeak: UInt64, residentSize: UInt64) {
        self.physFootprint = physFootprint
        self.physFootprintPeak = physFootprintPeak
        self.residentSize = residentSize
    }
}

/// Samples this process only; use `ProcessSampler` for other processes (footprint and peak only).
public enum MemorySampler {
    public static func sample() throws(SamplerError) -> MemoryUsage {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { throw .kern(result) }
        return MemoryUsage(
            physFootprint: info.phys_footprint,
            physFootprintPeak: UInt64(max(0, info.ledger_phys_footprint_peak)),
            residentSize: info.resident_size
        )
    }
}

/// Sampler failure with the underlying error code.
public enum SamplerError: Error, Sendable, Hashable {
    /// `proc_pid_rusage` failed (e.g. `ESRCH`, `EPERM`).
    case rusage(errno: Int32)
    /// A Mach call failed.
    case kern(kern_return_t)
}
