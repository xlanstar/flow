import Benchmark
@_spi(Benchmark) import FlowEngine
import FlowMedia
import FlowModuleAPI

func presenterBridgeBenchmarks() {
    // Metal's presented handler per frame: count it, update the presentation latency estimate, and count it late if it
    // appeared more than half a refresh later than the estimate; alternately on time and late.
    Benchmark("PresenterBridge.frameDidPresent", configuration: hotPathConfiguration(.kilo)) { benchmark in
        let bridge = PresenterBridge(statistics: PlaybackStatistics(), latency: PresentationLatencyEstimator(), onTargetChange: {})
        benchmark.measure(keeping: bridge) {
            for index in benchmark.scaledIterations {
                let expected = HostTime(nanoseconds: UInt64(index + 1) * 16_666_667)
                let late: Int64 = index.isMultiple(of: 2) ? 1_000_000 : 20_000_000
                bridge.frameDidPresent(PresentedFrame(
                    pts: MediaTime(value: Int64(index), timescale: 60), generation: 1, expectedTime: expected,
                    presentedTime: expected.advanced(by: late)
                ))
            }
        }
    }
}
