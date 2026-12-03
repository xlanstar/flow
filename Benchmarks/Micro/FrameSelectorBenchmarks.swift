import Benchmark
@_spi(Benchmark) import FlowEngine
import FlowMedia
import FlowModuleAPI

func frameSelectorBenchmarks() {
    // Render thread per vsync: a decoded frame arrives and the selector advances to it.
    Benchmark("FrameSelector.select", configuration: hotPathConfiguration(.kilo)) { benchmark in
        let pixelBuffer = makePixelBuffer()
        let queue = FrameQueue(capacity: 16)
        var selector = FrameSelector()
        let duration = MediaTime(value: 1, timescale: 30)
        let warmup = VideoFrame(pixelBuffer: pixelBuffer, pts: .zero, duration: duration, color: .bt709, geometry: .identity, generation: 0)
        _ = queue.push(warmup)
        blackHole(selector.select(from: queue, generation: 0, time: 0, running: true, margin: 4_000_000))
        benchmark.measure(keeping: queue, pixelBuffer) {
            for index in benchmark.scaledIterations {
                let pts = MediaTime(value: Int64(index), timescale: 30)
                _ = queue.push(VideoFrame(
                    pixelBuffer: pixelBuffer, pts: pts, duration: duration, color: .bt709, geometry: .identity, generation: 1
                ))
                blackHole(selector.select(from: queue, generation: 1, time: pts.nanoseconds, running: true, margin: 4_000_000))
            }
        }
    }
}
