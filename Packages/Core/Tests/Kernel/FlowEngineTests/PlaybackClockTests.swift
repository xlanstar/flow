@_spi(Benchmark) import FlowEngine
import FlowMedia
import FlowTestSupport
import Foundation
import Synchronization
import Testing

private func ms(_ value: Double) -> Int64 { Int64(value * 1_000_000) }

struct PlaybackClockTests {
    let host = ManualHostClock()

    @Test func heldClockDoesNotAdvance() {
        let clock = PlaybackClock(hostClock: host)
        clock.hold(at: ms(5000))
        host.advance(milliseconds: 100)
        #expect(clock.now() == MediaTime(nanoseconds: ms(5000)))
    }

    @Test func runsAtRateFromAnchor() {
        let clock = PlaybackClock(hostClock: host)
        clock.start(at: ms(10_000), rate: 1)
        host.advance(milliseconds: 500)
        #expect(clock.now().nanoseconds == ms(10_500))
        clock.changeRate(to: 2)
        #expect(clock.now().nanoseconds == ms(10_500), "Rate change must keep media time continuous")
        host.advance(milliseconds: 250)
        #expect(clock.now().nanoseconds == ms(11_000))
        clock.pause()
        host.advance(milliseconds: 1000)
        #expect(clock.now().nanoseconds == ms(11_000))
        #expect(!clock.anchor().isRunning)
    }

    @Test func stoppedClockTakesAudioAnchorExactly() {
        let clock = PlaybackClock(hostClock: host)
        clock.hold(at: ms(2000))
        let heard = host.now().advanced(by: ms(20))
        clock.steer(toward: ms(2000), heardAt: heard, rate: 1, resync: false, since: clock.currentVersion)
        #expect(clock.media(at: heard) == ms(2000))
        #expect(clock.anchor().rate == 1)
    }

    @Test func smallErrorsSlewWithoutJumping() {
        let clock = PlaybackClock(hostClock: host)
        clock.start(at: 0, rate: 1)
        host.advance(milliseconds: 100)
        let before = clock.now().nanoseconds
        // Audio says we are 10 ms ahead of the clock.
        clock.steer(toward: ms(110), heardAt: host.now(), rate: 1, resync: false, since: clock.currentVersion)
        #expect(clock.now().nanoseconds == before, "Slewing re-anchors continuously")
        let rate = clock.anchor().rate
        #expect(rate > 1 && rate <= 1.005)
        // Converges: keep reporting the audio clock every 10 ms.
        var audio = ms(110)
        for _ in 0..<400 {
            host.advance(milliseconds: 10)
            audio += ms(10)
            clock.steer(toward: audio, heardAt: host.now(), rate: 1, resync: false, since: clock.currentVersion)
        }
        #expect(abs(clock.now().nanoseconds - audio) < ms(1))
        #expect(abs(clock.anchor().rate - 1) < 0.001)
    }

    @Test func readsStayMonotonicUnderJitteryAudioUpdates() {
        let clock = PlaybackClock(hostClock: host)
        clock.hold(at: 0)
        var audio: Int64 = 0
        var lastRead = Int64.min
        var generator = SystemRandomNumberGenerator()
        for step in 0..<2000 {
            host.advance(milliseconds: 10)
            audio += ms(10)
            // ±2 ms timestamp jitter, 20 ms output latency.
            let jitter = Int64.random(in: -ms(2)...ms(2), using: &generator)
            clock.steer(toward: audio, heardAt: host.now().advanced(by: ms(20) + jitter), rate: 1, resync: step == 1000, since: clock.currentVersion)
            // Render thread reads ~one refresh ahead each vsync.
            let read = clock.media(at: host.now().advanced(by: ms(16)))
            #expect(read >= lastRead)
            lastRead = read
        }
    }

    /// The audio's first anchor, heard in the future, written while `now()` reads (its thread preempted): the read is
    /// the held clock or the started one, never earlier than both.
    @Test func startDuringAReadIsNeverEarlierThanBoth() {
        let interrupted = InterruptedHostClock(host)
        let clock = PlaybackClock(hostClock: interrupted)
        clock.hold(at: ms(1000))
        let latency = ms(15)
        interrupted.onRead.withLock {
            $0 = {
                host.advance(milliseconds: 2)
                clock.steer(toward: ms(1000), heardAt: host.now().advanced(by: latency), rate: 1, resync: false, since: clock.currentVersion)
            }
        }
        #expect(clock.now().nanoseconds >= ms(1000) - latency)
        #expect(clock.anchor().isRunning, "Started during the read")
    }

    /// The audio's first anchor written while `pause()` takes the time: the hold is where the clock was, not the new
    /// anchor before it was written.
    @Test func startDuringAPauseHoldsNoEarlierThanBoth() {
        let interrupted = InterruptedHostClock(host)
        let clock = PlaybackClock(hostClock: interrupted)
        clock.hold(at: ms(1000))
        let latency = ms(15)
        interrupted.onRead.withLock {
            $0 = {
                host.advance(milliseconds: 2)
                clock.steer(toward: ms(1000), heardAt: host.now().advanced(by: latency), rate: 1, resync: false, since: clock.currentVersion)
            }
        }
        clock.pause()
        #expect(!clock.anchor().isRunning)
        #expect(clock.anchor().media >= ms(1000) - latency)
    }

    @Test func largeErrorResyncsImmediately() {
        let clock = PlaybackClock(hostClock: host)
        clock.start(at: 0, rate: 1)
        clock.steer(toward: ms(500), heardAt: host.now(), rate: 1, resync: false, since: clock.currentVersion)
        #expect(clock.now().nanoseconds == ms(500))
    }

    @Test(.timeLimit(.minutes(1)))
    func concurrentWritersNeverTearReads() async {
        let clock = PlaybackClock(hostClock: host)
        let torn = Atomic<Int>(0)
        let writes = 200_000
        await withTaskGroup { group in
            group.addTask {
                for step in 1...writes {
                    clock.set(ClockAnchor(hostTime: HostTime(nanoseconds: UInt64(step)), media: Int64(step) * 7, rate: Double(step)))
                }
            }
            group.addTask {
                for step in 1...writes {
                    clock.trySet(
                        ClockAnchor(hostTime: HostTime(nanoseconds: UInt64(step)), media: Int64(step) * 7, rate: Double(step)),
                        since: clock.currentVersion
                    )
                }
            }
            for _ in 0..<2 {
                group.addTask {
                    for _ in 0..<writes {
                        let anchor = clock.anchor()
                        let host = Int64(anchor.hostTime.nanoseconds)
                        if anchor.media != host * 7 || anchor.rate != Double(host) {
                            torn.wrappingAdd(1, ordering: .relaxed)
                        }
                    }
                }
            }
        }
        #expect(torn.load(ordering: .relaxed) == 0)
    }
}

/// `base`, but runs `onRead` once after taking the time it returns: a write landing between a reader's two reads.
private final class InterruptedHostClock: HostClock {
    let base: ManualHostClock
    let onRead = Mutex<(@Sendable () -> Void)?>(nil)

    init(_ base: ManualHostClock) {
        self.base = base
    }

    func now() -> HostTime {
        let time = base.now()
        let body = onRead.withLock { body in
            defer { body = nil }
            return body
        }
        body?()
        return time
    }

    func sleep(until deadline: HostTime) async throws {
        try await base.sleep(until: deadline)
    }
}
