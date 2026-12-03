import Benchmark
import FlowGraph
import FlowMedia
@_spi(Benchmark) import FlowMetal

func displayProgramBenchmarks() {
    // Render thread per frame: uniforms for the PERF-01 source drawn into its 1080p drawable.
    Benchmark("DisplayProgram.uniforms", configuration: hotPathConfiguration(.mega)) { benchmark in
        let probe = try DisplayProgramProbe(DisplayGraph.compile(perf01DisplayGraphInput).plan)
        let luma = PixelSize(width: 3840, height: 2160)
        let chroma = PixelSize(width: 1920, height: 1080)
        benchmark.measure {
            for _ in benchmark.scaledIterations {
                // `identity`: constant sizes would let the optimizer hoist the call out of the loop.
                blackHole(probe.uniforms(luma: identity(luma), chroma: chroma))
            }
        }
    }
}
