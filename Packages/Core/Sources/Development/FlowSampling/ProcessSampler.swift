public import Darwin

/// Cumulative process usage from `proc_pid_rusage(RUSAGE_INFO_V6)`.
///
/// Subtract with `delta(since:)` for an interval. Times are nanoseconds.
public struct ProcessUsage: Sendable, Codable, Hashable {
    public var pid: Int32
    /// `CLOCK_UPTIME_RAW` at sampling.
    public var timestampNanoseconds: UInt64
    /// `CLOCK_UPTIME_RAW` at process start (`ri_proc_start_abstime`), not cumulative.
    public var startNanoseconds: UInt64
    public var userTimeNanoseconds: UInt64
    public var systemTimeNanoseconds: UInt64
    /// User + system time on performance cores; the rest ran on efficiency cores.
    public var performanceCoreTimeNanoseconds: UInt64
    public var instructions: UInt64
    public var cycles: UInt64
    /// Wakeups from package idle.
    public var pkgIdleWakeups: UInt64
    public var interruptWakeups: UInt64
    /// Estimated energy (`ri_energy_nj`).
    public var energyNj: UInt64
    /// Current value, not cumulative.
    public var physFootprint: UInt64
    /// Lifetime peak, not cumulative.
    public var physFootprintPeak: UInt64

    public init(
        pid: Int32, timestampNanoseconds: UInt64, startNanoseconds: UInt64, userTimeNanoseconds: UInt64, systemTimeNanoseconds: UInt64,
        performanceCoreTimeNanoseconds: UInt64, instructions: UInt64, cycles: UInt64, pkgIdleWakeups: UInt64, interruptWakeups: UInt64,
        energyNj: UInt64, physFootprint: UInt64, physFootprintPeak: UInt64
    ) {
        self.pid = pid
        self.timestampNanoseconds = timestampNanoseconds
        self.startNanoseconds = startNanoseconds
        self.userTimeNanoseconds = userTimeNanoseconds
        self.systemTimeNanoseconds = systemTimeNanoseconds
        self.performanceCoreTimeNanoseconds = performanceCoreTimeNanoseconds
        self.instructions = instructions
        self.cycles = cycles
        self.pkgIdleWakeups = pkgIdleWakeups
        self.interruptWakeups = interruptWakeups
        self.energyNj = energyNj
        self.physFootprint = physFootprint
        self.physFootprintPeak = physFootprintPeak
    }

    /// CPU time (user + system).
    public var cpuTimeNanoseconds: UInt64 { userTimeNanoseconds + systemTimeNanoseconds }

    /// Interval since `earlier`: cumulative fields are differences; start and footprint fields keep the current values.
    public func delta(since earlier: ProcessUsage) -> ProcessUsage {
        ProcessUsage(
            pid: pid,
            timestampNanoseconds: timestampNanoseconds &- earlier.timestampNanoseconds,
            startNanoseconds: startNanoseconds,
            userTimeNanoseconds: userTimeNanoseconds &- earlier.userTimeNanoseconds,
            systemTimeNanoseconds: systemTimeNanoseconds &- earlier.systemTimeNanoseconds,
            performanceCoreTimeNanoseconds: performanceCoreTimeNanoseconds &- earlier.performanceCoreTimeNanoseconds,
            instructions: instructions &- earlier.instructions,
            cycles: cycles &- earlier.cycles,
            pkgIdleWakeups: pkgIdleWakeups &- earlier.pkgIdleWakeups,
            interruptWakeups: interruptWakeups &- earlier.interruptWakeups,
            energyNj: energyNj &- earlier.energyNj,
            physFootprint: physFootprint,
            physFootprintPeak: physFootprintPeak
        )
    }
}

/// Samples any same-user process, e.g. `VTDecoderXPCService` (docs/benchmark.md#cpu).
public enum ProcessSampler {
    /// Samples `pid` (default: this process).
    public static func sample(pid: Int32 = getpid()) throws(SamplerError) -> ProcessUsage {
        var info = rusage_info_v6()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V6, $0)
            }
        }
        guard result == 0 else { throw .rusage(errno: errno) }
        return ProcessUsage(
            pid: pid,
            timestampNanoseconds: clock_gettime_nsec_np(CLOCK_UPTIME_RAW),
            // rusage times are mach absolute units, not ns.
            startNanoseconds: MachTime.nanoseconds(info.ri_proc_start_abstime),
            userTimeNanoseconds: MachTime.nanoseconds(info.ri_user_time),
            systemTimeNanoseconds: MachTime.nanoseconds(info.ri_system_time),
            performanceCoreTimeNanoseconds: MachTime.nanoseconds(info.ri_user_ptime + info.ri_system_ptime),
            instructions: info.ri_instructions,
            cycles: info.ri_cycles,
            pkgIdleWakeups: info.ri_pkg_idle_wkups,
            interruptWakeups: info.ri_interrupt_wkups,
            energyNj: info.ri_energy_nj,
            physFootprint: info.ri_phys_footprint,
            physFootprintPeak: info.ri_lifetime_max_phys_footprint
        )
    }

    /// PIDs whose process name equals `name`.
    public static func pids(named name: String) -> [Int32] {
        let capacity = Int(proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)) / MemoryLayout<Int32>.size
        guard capacity > 0 else { return [] }
        // Headroom for processes spawned between the two calls.
        var pids = [Int32](repeating: 0, count: capacity + 64)
        let bytes = pids.withUnsafeMutableBytes {
            proc_listpids(UInt32(PROC_ALL_PIDS), 0, $0.baseAddress, Int32($0.count))
        }
        let count = max(0, Int(bytes) / MemoryLayout<Int32>.size)
        var buffer = [CChar](repeating: 0, count: Int(MAXCOMLEN) * 2 + 1)
        return pids.prefix(count).filter { pid in
            guard pid > 0 else { return false }
            let length = proc_name(pid, &buffer, UInt32(buffer.count))
            guard length > 0 else { return false }
            let nameBytes = buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }
            return String(decoding: nameBytes, as: UTF8.self) == name
        }
    }
}

enum MachTime {
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    static func nanoseconds(_ ticks: UInt64) -> UInt64 {
        let (high, low) = ticks.multipliedFullWidth(by: UInt64(timebase.numer))
        return UInt64(timebase.denom).dividingFullWidth((high, low)).quotient
    }
}
