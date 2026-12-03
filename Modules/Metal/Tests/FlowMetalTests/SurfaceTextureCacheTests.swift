@_spi(Benchmark) @testable import FlowMetal
import CoreVideo
import FlowMedia
import FlowModuleAPI
import IOSurface
import Metal
import Testing

extension Metal4Tests {
    @Suite("SurfaceTextureCache")
    struct SurfaceTextureCacheTests {
        static func surface(of buffer: CVPixelBuffer) throws -> IOSurfaceRef {
            try #require(CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue())
        }

        @Test(arguments: [
            (VideoPixelFormat.nv12, MTLPixelFormat.r8Unorm, MTLPixelFormat?.some(.rg8Unorm)),
            (.p010, .r16Unorm, .rg16Unorm),
            (.nv16, .r8Unorm, .rg8Unorm),
            (.p210, .r16Unorm, .rg16Unorm),
            (.nv24, .r8Unorm, .rg8Unorm),
            (.p410, .r16Unorm, .rg16Unorm),
            (.gray, .r8Unorm, nil),
            (.gray10, .r16Unorm, nil),
            (.yuv420p, .r8Unorm, .r8Unorm),
            (.yuv422p, .r8Unorm, .r8Unorm),
            (.yuv444p, .r8Unorm, .r8Unorm),
            (.yuv420p10, .r16Unorm, .r16Unorm),
            (.yuv422p10, .r16Unorm, .r16Unorm),
            (.yuv444p10, .r16Unorm, .r16Unorm),
        ])
        func planesAreZeroCopyViews(format: VideoPixelFormat, luma: MTLPixelFormat, chroma: MTLPixelFormat?) throws {
            let context = try requireContext()
            let size = PixelSize(width: 64, height: 36)
            let shift = format.bitDepth - 8
            let black = YCbCr(y: 16 << shift, cb: 128 << shift, cr: 128 << shift)
            let buffer = try makePixelBuffer(format, range: .limited, size: size) { _, _ in black }
            let cache = SurfaceTextureCache<SourceTextures>(device: context.device)
            let surface = try Self.surface(of: buffer)
            let found = try #require(cache.textures(for: buffer, frame: 1, completed: 0, created: { _ in }, evicted: { _ in }))
            let source = found.textures

            #expect(!found.isTransient)
            #expect(source.format == format)
            #expect(source.count == format.planeLayout.planeCount)
            #expect(source[0].pixelFormat == luma)
            #expect(source.size(ofPlane: 0) == size)
            for plane in 1..<source.count {
                #expect(source[plane].pixelFormat == chroma)
                #expect(source.size(ofPlane: plane) == format.planeSize(plane, for: size))
            }
            #expect(source.areViews(of: surface))
        }

        @Test("Overlays: BGRA only, one view of the surface")
        func overlayTextures() throws {
            let context = try requireContext()
            let cache = SurfaceTextureCache<OverlayTexture>(device: context.device)
            let image = try makeOverlayImage(size: PixelSize(width: 16, height: 8)) { _, _ in .zero }
            let surface = try Self.surface(of: image)
            let found = try #require(cache.textures(for: image, frame: 1, completed: 0, created: { _ in }, evicted: { _ in }))
            #expect(found.textures.texture.pixelFormat == .bgra8Unorm)
            #expect(found.textures.texture.iosurface === surface)
            let video = try makePixelBuffer(.nv12, range: .limited, size: PixelSize(width: 16, height: 8)) { _, _ in YCbCr(y: 16, cb: 128, cr: 128) }
            #expect(cache.textures(for: video, frame: 2, completed: 1, created: { _ in }, evicted: { _ in }) == nil)
        }

        @Test("When every entry is in flight a new surface is not cached; the least recently used one goes first")
        func evictsLeastRecentlyUsedNotInFlight() throws {
            let context = try requireContext()
            let cache = SurfaceTextureCache<OverlayTexture>(device: context.device)
            let images = try (0...OverlayTexture.cacheCapacity).map { _ in
                try makeOverlayImage(size: PixelSize(width: 4, height: 4)) { _, _ in .zero }
            }
            var created = 0
            var evicted = 0
            func look(_ index: Int, frame: UInt64, completed: UInt64) -> Bool? {
                cache.textures(
                    for: images[index], frame: frame, completed: completed,
                    created: { _ in created += 1 }, evicted: { _ in evicted += 1 }
                )?.isTransient
            }
            for index in 0..<OverlayTexture.cacheCapacity {
                #expect(look(index, frame: UInt64(index + 1), completed: 0) == false)
            }
            #expect(cache.count == OverlayTexture.cacheCapacity)
            let last = UInt64(OverlayTexture.cacheCapacity)
            #expect(look(OverlayTexture.cacheCapacity, frame: last + 1, completed: 0) == true, "All in flight")
            #expect(evicted == 0)
            #expect(look(OverlayTexture.cacheCapacity, frame: last + 2, completed: 1) == false, "Replaces frame 1's entry")
            #expect(evicted == 1)
            #expect(look(1, frame: last + 3, completed: 2) == false)
            #expect(created == OverlayTexture.cacheCapacity + 2)
            #expect(cache.texturesCreated == created)
        }

        @Test("Entries unused for staleAfter frames are dropped once no frame in flight reads them")
        func dropsStaleEntries() throws {
            let context = try requireContext()
            let cache = SurfaceTextureCache<OverlayTexture>(device: context.device)
            let image = try makeOverlayImage(size: PixelSize(width: 4, height: 4)) { _, _ in .zero }
            _ = cache.textures(for: image, frame: 1, completed: 0, created: { _ in }, evicted: { _ in })
            var evicted = 0
            cache.evictStale(frame: OverlayTexture.staleAfter, completed: 0) { _ in evicted += 1 }
            #expect(evicted == 0 && !cache.isEmpty, "Not yet stale")
            cache.evictStale(frame: OverlayTexture.staleAfter + 1, completed: 0) { _ in evicted += 1 }
            #expect(evicted == 0 && !cache.isEmpty, "Still in flight")
            cache.evictStale(frame: OverlayTexture.staleAfter + 1, completed: 1) { _ in evicted += 1 }
            #expect(evicted == 1 && cache.isEmpty)
        }
    }
}
