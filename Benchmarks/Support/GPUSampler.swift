import Foundation
import IOKit

/// Per-process GPU time and device utilization from the IORegistry; no root needed (docs/benchmark.md#comparison-with-other-players).
///
/// Each Metal client is an `AGXDeviceUserClient` under the `IOAccelerator`, with its creator (`pid N, name`) and
/// `AppUsage` entries whose `accumulatedGPUTime` (ns) Activity Monitor's GPU column also reads.
public enum GPUSampler {
    public struct Client: Sendable {
        public var pid: Int32
        public var name: String
        public var gpuTimeNanoseconds: UInt64
    }

    /// Accumulated GPU time per process, summed over its clients.
    public static func clients() -> [Int32: Client] {
        let accelerator = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOAccelerator"))
        guard accelerator != 0 else { return [:] }
        defer { IOObjectRelease(accelerator) }
        var iterator = io_iterator_t()
        guard IORegistryEntryGetChildIterator(accelerator, kIOServicePlane, &iterator) == KERN_SUCCESS else { return [:] }
        defer { IOObjectRelease(iterator) }
        var result: [Int32: Client] = [:]
        while case let child = IOIteratorNext(iterator), child != 0 {
            defer { IOObjectRelease(child) }
            guard let creator = property(child, "IOUserClientCreator") as? String,
                  let (pid, name) = parse(creator),
                  let usage = property(child, "AppUsage") as? [[String: Any]]
            else { continue }
            let time = usage.reduce(UInt64(0)) { $0 + (($1["accumulatedGPUTime"] as? NSNumber)?.uint64Value ?? 0) }
            result[pid, default: Client(pid: pid, name: name, gpuTimeNanoseconds: 0)].gpuTimeNanoseconds += time
        }
        return result
    }

    /// System-wide `Device Utilization %` of the GPU right now.
    public static func deviceUtilization() -> Int? {
        let accelerator = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOAccelerator"))
        guard accelerator != 0 else { return nil }
        defer { IOObjectRelease(accelerator) }
        let statistics = property(accelerator, "PerformanceStatistics") as? [String: Any]
        return (statistics?["Device Utilization %"] as? NSNumber)?.intValue
    }

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    // "pid 418, WindowServer"
    private static func parse(_ creator: String) -> (Int32, String)? {
        guard creator.hasPrefix("pid "), let comma = creator.firstIndex(of: ","), let pid = Int32(creator[creator.index(
            creator.startIndex,
            offsetBy: 4
        )..<comma]) else { return nil }
        return (pid, creator[creator.index(after: comma)...].trimmingCharacters(in: .whitespaces))
    }
}
