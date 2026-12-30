import Benchmark
import CoreVideo
import FlowMedia
@_spi(Benchmark) import FlowMetal
import FlowModuleAPI

func surfaceTextureCacheBenchmarks() {
    // Needs a GPU; registered only where Metal has one.
    guard (try? TextureCacheProbe()) != nil else { return }
    interpolatedPlanesBenchmark()

    // Render thread per frame in steady playback: the decoder cycles a pool of 8 P010 surfaces (DPB plus queued output),
    // all cached, with 3 frames in flight on the GPU. Every 256th frame also scans for stale entries.
    Benchmark("SurfaceTextureCache.planes", configuration: hotPathConfiguration(.kilo)) { benchmark in
        let probe = try TextureCacheProbe()
        let pool = (0..<8).map { index in
            makeFrame(makePixelBuffer(width: 256, height: 144, format: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange), index: index, rate: 60)
        }
        func planes(_ frame: Int) {
            let number = UInt64(frame)
            probe.sourceTextures(pool[frame % pool.count], number: number, completed: number > 3 ? number - 3 : 0)
        }
        // The first frame on each surface creates its textures, as when playback starts.
        for frame in 1...pool.count {
            planes(frame)
        }
        benchmark.measure(keeping: probe, pool) {
            for index in benchmark.scaledIterations {
                planes(pool.count + 1 + index)
            }
        }
    }

    // Render thread per frame drawn with subtitles: the renderer's pool of 3 BGRA surfaces, all cached, a new overlay every
    // 30 frames, 3 frames in flight on the GPU. Every 256th frame also scans for stale entries.
    Benchmark("SurfaceTextureCache.overlay", configuration: hotPathConfiguration(.kilo)) { benchmark in
        let probe = try TextureCacheProbe()
        let target = OverlayTarget(size: PixelSize(width: 1920, height: 1080), video: PixelRect(x: 0, y: 0, width: 1920, height: 1080))
        let pool = (0..<3).map { _ in
            OverlayFrame(
                image: makePixelBuffer(width: 1280, height: 144, format: kCVPixelFormatType_32BGRA),
                rect: PixelRect(x: 320, y: 900, width: 1280, height: 144),
                target: target
            )
        }
        func texture(_ frame: Int) {
            let number = UInt64(frame)
            probe.overlayTexture(pool[frame / 30 % pool.count], number: number, completed: number > 3 ? number - 3 : 0)
        }
        // Each surface's first overlay creates its texture, as when subtitles start.
        for frame in 1...(30 * pool.count) {
            texture(frame)
        }
        benchmark.measure(keeping: probe, pool) {
            for index in benchmark.scaledIterations {
                texture(30 * pool.count + 1 + index)
            }
        }
    }
}

private func interpolatedPlanesBenchmark() {
    // `SurfaceTextureCache.planes` while a Frame Graph interpolates 24 to 120 fps from software decoding: 50 surfaces the
    // interpolator draws into and, for one frame in five, 25 of the decoder's, so a lookup passes half of 75 entries.
    Benchmark("SurfaceTextureCache.planes.interpolated", configuration: hotPathConfiguration(.kilo)) { benchmark in
        let probe = try TextureCacheProbe()
        let pool = (0..<75).map { index in
            makeFrame(makePixelBuffer(width: 256, height: 144, format: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange), index: index, rate: 120)
        }
        // The turn of both pools: 125 frames for the decoder's, 62.5 for the interpolator's.
        let turn = (0..<250).map { frame -> VideoFrame in
            let fifth = frame / 5
            return frame.isMultiple(of: 5) ? pool[50 + fifth % 25] : pool[(frame - fifth - 1) % 50]
        }
        func planes(_ frame: Int) {
            let number = UInt64(frame)
            probe.sourceTextures(turn[frame % turn.count], number: number, completed: number > 3 ? number - 3 : 0)
        }
        // The first frame on each surface creates its textures.
        for frame in 1...turn.count {
            planes(frame)
        }
        benchmark.measure(keeping: probe, turn) {
            for index in benchmark.scaledIterations {
                planes(turn.count + 1 + index)
            }
        }
    }
}
