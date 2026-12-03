@testable import FlowMetal
import CoreVideo
import FlowMedia
import FlowModuleAPI
import Metal
import Testing

extension Metal4Tests {
    @Suite("SurfaceResidency")
    struct SurfaceResidencyTests {
        static let size = PixelSize(width: 16, height: 16)

        static func residency() throws -> SurfaceResidency {
            try SurfaceResidency(device: requireContext().device, label: "test", slots: 2, statistics: MetalDisplayStatistics())
        }

        static func buffer(_ index: Int) throws -> CVPixelBuffer {
            try makePixelBuffer(.nv12, range: .limited, size: size) { _, _ in YCbCr(y: 16 + index, cb: 128, cr: 128) }
        }

        @Test("Cached textures stay resident; a frame's own textures leave with its slot when every entry is in flight")
        func transientTexturesLeaveWithTheirSlot() throws {
            let residency = try Self.residency()
            // Frames 1...32 never complete, so the cache cannot evict any of them.
            var cached: [SourceTextures] = []
            for frame in 1...SourceTextures.cacheCapacity {
                try cached.append(#require(residency.sourceTextures(for: Self.buffer(frame), frame: UInt64(frame), completed: 0, slot: 0)))
            }
            let frame = UInt64(SourceTextures.cacheCapacity + 1)
            let transient = try #require(residency.sourceTextures(for: Self.buffer(0), frame: frame, completed: 0, slot: 1))
            #expect(residency.cachedSurfaceCount == SourceTextures.cacheCapacity)
            #expect(transient[0].isResident(in: residency))

            residency.release(slot: 1)
            #expect(!transient[0].isResident(in: residency) && !transient[1].isResident(in: residency))
            #expect(cached.allSatisfy { $0[0].isResident(in: residency) && $0[1].isResident(in: residency) })
        }

        @Test("Idle release drops completed entries out of the set at once and keeps what frames in flight read")
        func idleReleaseKeepsFramesInFlight() throws {
            let residency = try Self.residency()
            let done = try #require(residency.sourceTextures(for: Self.buffer(0), frame: 1, completed: 0, slot: 0))
            let inFlight = try #require(residency.sourceTextures(for: Self.buffer(1), frame: 2, completed: 0, slot: 1))
            let image = try makeOverlayImage(size: Self.size) { _, _ in .zero }
            let overlay = try #require(residency.overlayTexture(for: image, frame: 1, completed: 0, slot: 0))

            residency.releaseIdle(completed: 1)
            #expect(residency.cachedSurfaceCount == 1)
            #expect(!done[0].isResident(in: residency) && !done[1].isResident(in: residency))
            #expect(!overlay.texture.isResident(in: residency))
            #expect(inFlight[0].isResident(in: residency) && inFlight[1].isResident(in: residency))
        }

        @Test("Overlay textures unused for a while leave the set once their frame completes")
        func idleOverlaysLeave() throws {
            let residency = try Self.residency()
            let image = try makeOverlayImage(size: Self.size) { _, _ in .zero }
            let overlay = try #require(residency.overlayTexture(for: image, frame: 1, completed: 0, slot: 0))
            residency.release(slot: 0)
            #expect(overlay.texture.isResident(in: residency))

            residency.releaseIdleOverlays(frame: 1 + OverlayTexture.staleAfter, completed: 1, slot: 1)
            #expect(overlay.texture.isResident(in: residency))
            residency.release(slot: 1)
            #expect(!overlay.texture.isResident(in: residency))
        }
    }
}

extension MTLTexture {
    fileprivate func isResident(in residency: SurfaceResidency) -> Bool {
        residency.set.containsAllocation(self)
    }
}
