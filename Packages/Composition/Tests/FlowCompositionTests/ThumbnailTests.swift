import CoreVideo
import FlowComposition
import FlowDiagnostics
import FlowMedia
import FlowPlayerAPI
import IOSurface
import Testing

/// Seek bar thumbnails with the shipped modules (docs/architecture/engine.md#thumbnails). In `StructureTests`, which runs
/// serially, so nothing else moves the process-wide counters.
extension StructureTests {
    static let thumbnailBox = PixelSize(width: 160, height: 160)

    @Test("Thumbnails while playing: keyframes as tagged SDR images, outside the playback counters and submissions")
    func thumbnailsWhilePlaying() async throws {
        let offscreen = try await Offscreen(Self.fixture)
        #expect(await offscreen.warmUp())
        let start = try offscreen.sample
        for seconds in [1.1, 0.2, 1.7, 0.7] {
            let time = MediaTime(seconds: seconds)
            let thumbnail = try #require(try await offscreen.player.api.thumbnail(at: time, maxSize: Self.thumbnailBox))
            // Keyframes every 0.5 s (scripts/make-fixtures.sh).
            #expect(thumbnail.time <= time && thumbnail.time > time - MediaTime(seconds: 0.5), "\(seconds) s → \(thumbnail.time)")
            #expect(thumbnail.size == PixelSize(width: 160, height: 90))
            try expectImage(thumbnail)
        }
        let end = try offscreen.sample
        try expectSteadyState(start, end, of: offscreen)
        #expect((end.counters - start.counters).commandBufferSubmit == end.display.framesSubmitted - start.display.framesSubmitted, "Only playback submits")
        await offscreen.player.shutdown()
    }

    @Test("HDR10 thumbnails are tone mapped into an 8-bit SDR image")
    func hdrThumbnail() async throws {
        let offscreen = try await Offscreen("hevc10-hdr10.mp4")
        let thumbnail = try #require(try await offscreen.player.api.thumbnail(at: MediaTime(seconds: 1), maxSize: Self.thumbnailBox))
        #expect(thumbnail.size == PixelSize(width: 160, height: 90))
        try expectImage(thumbnail)
        await offscreen.player.shutdown()
    }

    /// A BGRA IOSurface with a color space and more than one gray level (testsrc2 is colorful).
    func expectImage(_ thumbnail: VideoThumbnail, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let surface = try #require(thumbnail.contents as? IOSurface, sourceLocation: sourceLocation)
        #expect(surface.pixelFormat == kCVPixelFormatType_32BGRA, sourceLocation: sourceLocation)
        #expect(IOSurfaceCopyValue(surface, kIOSurfaceColorSpace) != nil, sourceLocation: sourceLocation)
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        let row = surface.baseAddress.advanced(by: surface.height / 2 * surface.bytesPerRow)
        let levels = Set((0..<surface.width).map { row.load(fromByteOffset: $0 * 4, as: UInt32.self) & 0xFFFFFF })
        #expect(levels.count > 4, "\(levels.count) colors", sourceLocation: sourceLocation)
    }
}
