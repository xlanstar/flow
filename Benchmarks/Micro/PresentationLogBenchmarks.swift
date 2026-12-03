import Benchmark
import FlowMedia
@_spi(Benchmark) import FlowMetal
import FlowModuleAPI

func presentationLogBenchmarks() {
    // Per frame: the Render thread records what a drawable shows; Metal's presented handler reports it two frames later.
    Benchmark("PresentationLog.recordPresented", configuration: hotPathConfiguration(.kilo)) { benchmark in
        let lag = 2
        let pixelBuffer = makePixelBuffer()
        let frames = (0..<(benchmark.scaledIterations.count + lag)).map { makeFrame(pixelBuffer, index: $0, rate: 60) }
        let log = PresentationLog(client: StubClient())
        func record(_ index: Int) {
            log.record(drawableID: index, frame: frames[index], expectedTime: expectedTime(index))
        }
        for index in 0..<lag {
            record(index)
        }
        benchmark.measure(keeping: log, frames) {
            for index in benchmark.scaledIterations {
                record(index + lag)
                log.presented(drawableID: index, presentedTime: expectedTime(index).seconds + 0.001)
            }
        }
    }
}

private func expectedTime(_ index: Int) -> HostTime {
    HostTime(nanoseconds: UInt64(index + 1) * 16_666_667)
}

private final class StubClient: PresenterClient {
    func vsync(_ timing: VSyncTiming) {}
    func displayTargetDidChange() {}
    func frameDidPresent(_ frame: PresentedFrame) {
        blackHole(frame)
    }
}
