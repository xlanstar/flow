import BenchmarkSupport
import Darwin
import FlowSampling
import Foundation

enum ProcessLister {
    static func pids(named name: String) -> [Int32] {
        ProcessSampler.pids(named: name)
    }
}

/// CPU, energy, memory, and GPU of a set of processes at one point in time.
struct GroupSample {
    var usage: [Int32: ProcessUsage] = [:]
    var gpuTimeNanoseconds: [Int32: UInt64] = [:]

    static func take(_ pids: [Int32], gpu: [Int32: GPUSampler.Client]) -> GroupSample {
        var sample = GroupSample()
        for pid in pids {
            sample.usage[pid] = try? ProcessSampler.sample(pid: pid)
            sample.gpuTimeNanoseconds[pid] = gpu[pid]?.gpuTimeNanoseconds ?? 0
        }
        return sample
    }
}

/// A group's totals over the measured window; processes that exited inside it are dropped.
struct GroupDelta {
    var cpuTimeNanoseconds: UInt64 = 0
    var performanceCoreTimeNanoseconds: UInt64 = 0
    var instructions: UInt64 = 0
    var energyNj: UInt64 = 0
    var physFootprint: UInt64 = 0
    var gpuTimeNanoseconds: UInt64 = 0

    init() {}

    init(from start: GroupSample, to end: GroupSample) {
        for (pid, last) in end.usage {
            guard let first = start.usage[pid] else { continue }
            let delta = last.delta(since: first)
            cpuTimeNanoseconds += delta.cpuTimeNanoseconds
            performanceCoreTimeNanoseconds += delta.performanceCoreTimeNanoseconds
            instructions += delta.instructions
            energyNj += delta.energyNj
            physFootprint += last.physFootprint
        }
        for (pid, last) in end.gpuTimeNanoseconds {
            gpuTimeNanoseconds += last &- (start.gpuTimeNanoseconds[pid] ?? last)
        }
    }

    static func + (lhs: GroupDelta, rhs: GroupDelta) -> GroupDelta {
        var sum = lhs
        sum.cpuTimeNanoseconds += rhs.cpuTimeNanoseconds
        sum.performanceCoreTimeNanoseconds += rhs.performanceCoreTimeNanoseconds
        sum.instructions += rhs.instructions
        sum.energyNj += rhs.energyNj
        sum.physFootprint += rhs.physFootprint
        sum.gpuTimeNanoseconds += rhs.gpuTimeNanoseconds
        return sum
    }
}
