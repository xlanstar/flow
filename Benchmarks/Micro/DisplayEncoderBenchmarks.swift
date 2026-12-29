import Benchmark
import CoreVideo
import FlowGraph
import FlowMedia
@_spi(Benchmark) import FlowMetal
import FlowModuleAPI
import Metal

func displayEncoderBenchmarks() {
    // Needs a Metal 4 GPU; registered only where there is one.
    guard MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) == true else { return }

    // Render thread per frame: the PERF-01 source encoded into its 1080p target, the part of `Metal4DisplayPipeline.render`
    // from `begin` to `endCommandBuffer` (uniforms, argument table, dispatch). Never committed, so no Metal thread runs
    // while measuring. Metal allocates inside encoding, which the Render thread allows
    // (docs/architecture/engine.md#thread-classes).
    encodeBenchmark("DisplayEncoder.encode", overlay: false)
    // With subtitles: also the overlay's uniforms and texture, with the pipeline that blends it.
    encodeBenchmark("DisplayEncoder.encode.overlay", overlay: true)
}

private func encodeBenchmark(_ name: String, overlay: Bool) {
    Benchmark(name, configuration: exactAllocationConfiguration(.one)) { benchmark in
        var input = perf01DisplayGraphInput
        input.overlay = overlay
        let plan = try DisplayGraph.compile(input).plan
        let frame = VideoFrame(
            pixelBuffer: makePixelBuffer(
                width: input.source.size.width,
                height: input.source.size.height,
                format: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            ),
            pts: MediaTime(value: 0, timescale: 60),
            duration: MediaTime(value: 1, timescale: 60),
            color: input.source.color,
            geometry: input.source.geometry,
            generation: 1
        )
        let target = OverlayTarget(size: plan.output.size, video: plan.geometry.destination)
        let probe = try DisplayEncoderProbe(
            plan,
            frame: frame,
            overlay: overlay ? OverlayFrame(
                image: makePixelBuffer(width: 1280, height: 144, format: kCVPixelFormatType_32BGRA),
                rect: PixelRect(x: 320, y: 900, width: 1280, height: 144),
                target: target
            ) : nil
        )
        // Fails before measuring if Metal makes no encoder.
        guard probe.encode() else { return benchmark.error("no encoder") }
        var encoded = true
        benchmark.measure {
            for _ in benchmark.scaledIterations {
                encoded = probe.encode() && encoded
            }
        }
        if !encoded { benchmark.error("no encoder") }
    }
}
