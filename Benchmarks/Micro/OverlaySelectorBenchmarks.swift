import Benchmark
import CoreVideo
@_spi(Benchmark) import FlowEngine
import FlowMedia
import FlowModuleAPI

func overlaySelectorBenchmarks() {
    // Render thread per vsync with subtitles: the Subtitle thread queues the next overlay and the selector takes it at
    // its start, alternating between two images, so every call changes the overlay.
    Benchmark("OverlaySelector.select", configuration: hotPathConfiguration(.kilo)) { benchmark in
        let target = OverlayTarget(size: PixelSize(width: 1920, height: 1080), video: PixelRect(x: 0, y: 0, width: 1920, height: 1080))
        let frames = (0..<2).map { _ in
            OverlayFrame(
                image: makePixelBuffer(width: 640, height: 96, format: kCVPixelFormatType_32BGRA),
                rect: PixelRect(x: 640, y: 900, width: 640, height: 96),
                target: target
            )
        }
        let queue = OverlayQueue(capacity: 16)
        var selector = OverlaySelector()
        queue.push(OverlayEntry(start: 0, frame: frames[1], serial: 0))
        blackHole(selector.select(from: queue, time: 0))
        benchmark.measure(keeping: queue, frames) {
            for index in benchmark.scaledIterations {
                let start = Int64(index + 1) * 500_000_000
                queue.push(OverlayEntry(start: start, frame: frames[index % 2], serial: 0))
                blackHole(selector.select(from: queue, time: start))
            }
        }
    }
}
