import Darwin
import FlowSampling
import Foundation
import Testing

struct SamplerTests {
    @Test func processUsageGrowsWithCPUWork() throws {
        let before = try ProcessSampler.sample()
        #expect(spin(iterations: 10_000_000) != 0)
        let delta = try ProcessSampler.sample().delta(since: before)

        #expect(delta.pid == getpid())
        #expect(delta.cpuTimeNanoseconds > 0)
        #expect(delta.performanceCoreTimeNanoseconds <= delta.cpuTimeNanoseconds + 1000, "Rounding of mach ticks")
        #expect(delta.timestampNanoseconds > 0)
        #expect(delta.physFootprint > 0)
        #expect(delta.physFootprintPeak >= delta.physFootprint)
    }

    @Test(.requiresCPUCounters) func processCountersGrowWithCPUWork() throws {
        let before = try ProcessSampler.sample()
        #expect(spin(iterations: 10_000_000) != 0)
        let delta = try ProcessSampler.sample().delta(since: before)

        #expect(delta.instructions > 10_000_000)
        #expect(delta.cycles > 0)
    }

    // rusage reports mach ticks; a missing conversion would be off by 125/3 on Apple Silicon.
    @Test func processCPUTimeIsNanoseconds() throws {
        #expect(spin(iterations: 10_000_000) != 0)
        let usage = try ProcessSampler.sample()
        var reference = rusage()
        getrusage(RUSAGE_SELF, &reference)
        let referenceNanoseconds = Double(reference.ru_utime.tv_sec) * 1e9 + Double(reference.ru_utime.tv_usec) * 1e3
        let ratio = Double(usage.userTimeNanoseconds) / referenceNanoseconds
        #expect(ratio > 0.9 && ratio <= 1.01)
    }

    // Same clock as `timestampNanoseconds`; a missing mach-tick conversion would make the age 125/3 too long.
    @Test func processStartIsUptimeNanoseconds() throws {
        let usage = try ProcessSampler.sample()
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        try #require(sysctl(&name, 4, &info, &size, nil, 0) == 0)
        let started = info.kp_proc.p_un.__p_starttime
        var now = timeval()
        gettimeofday(&now, nil)
        let referenceAge = Double(now.tv_sec - started.tv_sec) * 1e9 + Double(now.tv_usec - started.tv_usec) * 1e3

        #expect(usage.startNanoseconds > 0)
        let age = Double(usage.timestampNanoseconds) - Double(usage.startNanoseconds)
        #expect(abs(age - referenceAge) < 50_000_000)
    }

    @Test func unknownPIDThrows() {
        #expect(throws: SamplerError.rusage(errno: ESRCH)) {
            try ProcessSampler.sample(pid: Int32.max)
        }
    }

    @Test func findsOwnProcessByName() {
        var buffer = [CChar](repeating: 0, count: 256)
        let length = proc_name(getpid(), &buffer, UInt32(buffer.count))
        let name = String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        #expect(ProcessSampler.pids(named: name).contains(getpid()))
    }

    @Test func memoryFootprintIsPositive() throws {
        let memory = try MemorySampler.sample()
        #expect(memory.physFootprint > 0)
        #expect(memory.physFootprintPeak >= memory.physFootprint)
        #expect(memory.residentSize > 0)
    }

    @Test func listsCurrentAndNamedThreads() throws {
        var currentID: UInt64 = 0
        pthread_threadid_np(nil, &currentID)

        let started = DispatchSemaphore(value: 0)
        let finish = DispatchSemaphore(value: 0)
        let thread = Thread {
            started.signal()
            finish.wait()
        }
        thread.name = "FlowTest.Sampler"
        thread.start()
        started.wait()
        defer { finish.signal() }

        let threads = try ThreadSampler.sample()
        let current = try #require(threads.first { $0.id == currentID })
        #expect(current.cpuTimeNanoseconds > 0)
        #expect(threads.contains { $0.name == "FlowTest.Sampler" })
    }

    @Test func threadCPUTimeIsNanoseconds() throws {
        var currentID: UInt64 = 0
        pthread_threadid_np(nil, &currentID)
        let before = try #require(ThreadSampler.sample().first { $0.id == currentID })
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        #expect(spin(iterations: 10_000_000) != 0)
        let referenceNanoseconds = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start)
        let after = try #require(ThreadSampler.sample().first { $0.id == currentID })

        // Against the thread's own CPU clock, not wall time, which a preempted thread outruns under load. The samples
        // around it add a little.
        let ratio = Double(after.cpuTimeNanoseconds - before.cpuTimeNanoseconds) / referenceNanoseconds
        #expect(ratio > 0.9 && ratio < 1.1)
    }

    @Test func usageRoundTripsThroughJSON() throws {
        let usage = try ProcessSampler.sample()
        let decoded = try JSONDecoder().decode(ProcessUsage.self, from: JSONEncoder().encode(usage))
        #expect(decoded == usage)
    }

    private func spin(iterations: Int) -> UInt64 {
        var value: UInt64 = 1
        for index in 0..<iterations {
            value = value &* 6_364_136_223_846_793_005 &+ UInt64(truncatingIfNeeded: index)
        }
        return value | 1
    }
}
