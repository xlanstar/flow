import Benchmark
@_spi(Benchmark) import FlowEngine
import FlowModuleAPI

func videoFrameSinkBenchmarks() {
    // The decoder hands over a decoded frame of the current generation (Video decode thread or VideoToolbox's callback).
    Benchmark("VideoFrameSink.push", configuration: hotPathConfiguration(.kilo)) { benchmark in
        let count = benchmark.scaledIterations.count
        let pixelBuffer = makePixelBuffer()
        let frames = (0..<count).map { makeFrame(pixelBuffer, index: $0, rate: 60) }
        // Room for every frame, so the Render thread never has to take any.
        let shared = PlaybackAtomics(statistics: PlaybackStatistics())
        let writer = FrameQueueWriter(queue: FrameQueue(capacity: count), shared: shared, sync: SyncController(clock: PlaybackClock(), shared: shared))
        let sink = VideoFrameSink(writer: SeekLandingFilter(writer: writer), shared: shared)
        benchmark.measure(keeping: sink, frames) {
            for index in benchmark.scaledIterations {
                sink.push(frames[index])
            }
        }
    }
}
