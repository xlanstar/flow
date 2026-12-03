@_spi(Benchmark) @testable import FlowMetal
import FlowMedia
import Testing

extension Metal4Tests {
    @Suite("Which commits report GPU time")
    struct GPUTimingSamplerTests {
        static let start = HostTime(nanoseconds: 1_000_000_000)

        /// Frames `1...count` that `sampler` measures at `now`, each completing as `failed` says.
        static func measured(
            _ sampler: GPUTimingSampler,
            frames: ClosedRange<UInt64>,
            at now: HostTime = start,
            failed: (UInt64) -> Bool = { _ in false }
        ) -> [UInt64] {
            frames.filter { frame in
                guard sampler.measure(frame: frame, now: { now }) else { return false }
                sampler.recordCompletion(failed: failed(frame))
                return true
            }
        }

        @Test("Unread, one frame in interval")
        func samplesUnread() {
            let sampler = GPUTimingSampler(measuresEveryFrame: false)
            #expect(Self.measured(sampler, frames: 1...48) == [16, 32, 48])
        }

        @Test("A presenter that reports completions gets every frame")
        func everyFrameWithCompletion() {
            let sampler = GPUTimingSampler(measuresEveryFrame: true)
            #expect(Self.measured(sampler, frames: 1...20) == Array(1...20))
        }

        @Test("Every frame within the read window, sampled again after it")
        func everyFrameWhileRead() {
            let sampler = GPUTimingSampler(measuresEveryFrame: false)
            sampler.recordRead(at: Self.start)
            #expect(Self.measured(sampler, frames: 1...5) == Array(1...5))
            let late = HostTime(nanoseconds: Self.start.nanoseconds + GPUTimingSampler.readWindowNanoseconds)
            #expect(Self.measured(sampler, frames: 6...32, at: late) == [16, 32])
        }

        @Test("After a failed frame, every frame until one succeeds")
        func everyFrameWhileFailing() {
            let sampler = GPUTimingSampler(measuresEveryFrame: false)
            #expect(Self.measured(sampler, frames: 1...20) { $0 == 16 || $0 == 17 } == [16, 17, 18])
            #expect(Self.measured(sampler, frames: 21...32) == [32])
        }
    }
}

extension Metal4Tests.GPUTimingSamplerTests {
    @Test("Passes: one frame in interval unread, every frame while read or overrunning")
    func timesPasses() {
        let sampler = GPUTimingSampler(measuresEveryFrame: true)
        let start = Self.start
        #expect((1...32).filter { sampler.timesPasses(frame: $0, overrunning: false) { start } } == [16, 32])
        #expect((1...3).filter { sampler.timesPasses(frame: $0, overrunning: true) { start } } == [1, 2, 3])
        sampler.recordRead(at: start)
        #expect((1...3).filter { sampler.timesPasses(frame: $0, overrunning: false) { start } } == [1, 2, 3])
    }
}
