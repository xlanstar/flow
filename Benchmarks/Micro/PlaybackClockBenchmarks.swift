import Benchmark
@_spi(Benchmark) import FlowEngine
import FlowMedia

func playbackClockBenchmarks() {
    Benchmark("PlaybackClock.read", configuration: hotPathConfiguration(.kilo)) { benchmark in
        let clock = PlaybackClock()
        clock.start(at: 0, rate: 1)
        let host = SystemHostClock()
        benchmark.measure(keeping: clock) {
            for _ in benchmark.scaledIterations {
                blackHole(clock.media(at: host.now()))
            }
        }
    }

    // Audio render thread, slewing: every 10 ms callback hears audio 1 ms off the clock, alternately late and early, so
    // each call changes the rate and publishes an anchor. The dead band, which writes nothing, is in `AudioRenderer.render.*`.
    Benchmark("PlaybackClock.steer", configuration: hotPathConfiguration(.kilo)) { benchmark in
        let host = ManualHostClock()
        let clock = PlaybackClock(hostClock: host, anchor: ClockAnchor(hostTime: HostTime(nanoseconds: 0), media: 0, rate: 1))
        benchmark.measure(keeping: clock) {
            for index in benchmark.scaledIterations {
                let time = HostTime(nanoseconds: UInt64(index + 1) * 10_000_000)
                host.set(time)
                let error: Int64 = index.isMultiple(of: 2) ? 1_000_000 : -1_000_000
                clock.steer(toward: Int64(time.nanoseconds) + error, heardAt: time, rate: 1, resync: false, since: clock.currentVersion)
            }
        }
    }
}
