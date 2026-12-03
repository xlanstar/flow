import Benchmark
import FlowGraph
import FlowMedia
import FlowModuleAPI

/// PERF-01 source into a 1080p window on an EDR display.
let perf01DisplayGraphInput = DisplayGraphInput(
    source: StreamSpec(
        size: PixelSize(width: 3840, height: 2160),
        pixelFormat: .p010,
        color: ColorInfo(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL, range: .limited, chromaLocation: .topLeft),
        hdr: HDRMetadata(displayLuminance: 0.0001...1000, maxCLL: 1000, maxFALL: 400),
        geometry: .identity
    ),
    outputSize: PixelSize(width: 1920, height: 1080),
    headroom: 16
)

// Compiles on load, resize, and `video.rotate`, off the data plane, so it allocates a fixed count per compile.
func displayGraphBenchmarks() {
    Benchmark("DisplayGraph.compile", configuration: exactAllocationConfiguration(.one, instructionsPercent: 5)) { benchmark in
        for _ in benchmark.scaledIterations {
            try blackHole(DisplayGraph.compile(perf01DisplayGraphInput))
        }
    }
}
