import CoreVideo
import FlowComposition
import FlowMedia
import FlowPlayerAPI
import IOSurface
import Testing

/// HEVC 4:2:2 / 4:4:4 end to end (FFmpeg, VideoToolbox, Metal 4) against a CPU reference. In `StructureTests`, which runs
/// serially.
extension StructureTests {
    /// The chroma pattern of scripts/make-fixtures.sh as a thumbnail at source size: BT.709 limited range, 4:2:2 chroma
    /// co-sited (docs/architecture/rendering.md#built-in-steps), so even columns show their chroma sample and odd ones the mean
    /// of two (neutral).
    @Test(arguments: ["hevc-yuv422.mp4", "hevc10-yuv422.mp4", "hevc-yuv444.mp4", "hevc10-yuv444.mp4"])
    func rangeExtensionColorsMatchReference(_ fixture: String) async throws {
        let size = PixelSize(width: 320, height: 180)
        let offscreen = try await Offscreen(fixture)
        let thumbnail = try #require(try await offscreen.player.api.thumbnail(at: .zero, maxSize: size))
        #expect(thumbnail.size == size)
        let surface = try #require(thumbnail.contents as? IOSurface)
        #expect(surface.pixelFormat == kCVPixelFormatType_32BGRA)
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }

        let horizontalFactor = fixture.contains("422") ? 2 : 1
        var mismatches: [String] = []
        // The last column's right neighbor is clamped, so it is left out.
        for y in [0, 1, 90, 179] {
            let row = surface.baseAddress.advanced(by: y * surface.bytesPerRow)
            for x in 0..<(size.width - 1) {
                let pixel = row.load(fromByteOffset: x * 4, as: UInt32.self)
                let actual = SIMD3(Int(pixel >> 16 & 0xFF), Int(pixel >> 8 & 0xFF), Int(pixel & 0xFF))
                let expected = Self.patternRGB(x: x, y: y, horizontalFactor: horizontalFactor)
                let difference = actual &- expected
                if [difference.x, difference.y, difference.z].contains(where: { abs($0) > 2 }) { mismatches.append("(\(x), \(y)): \(actual) ≠ \(expected)") }
            }
        }
        #expect(mismatches.isEmpty, "\(mismatches.count) pixels, first \(mismatches.prefix(4))")
        await offscreen.player.shutdown()
    }

    /// Monochrome through luma only: every pixel gray, with more than one level.
    @Test(arguments: ["h264-gray.mp4", "hevc-gray.mp4", "hevc10-gray.mp4"])
    func monochromeIsGray(_ fixture: String) async throws {
        let size = PixelSize(width: 320, height: 180)
        let offscreen = try await Offscreen(fixture)
        let thumbnail = try #require(try await offscreen.player.api.thumbnail(at: .zero, maxSize: size))
        let surface = try #require(thumbnail.contents as? IOSurface)
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }

        var colored = 0
        var levels = Set<UInt32>()
        for y in 0..<size.height {
            let row = surface.baseAddress.advanced(by: y * surface.bytesPerRow)
            for x in 0..<size.width {
                let pixel = row.load(fromByteOffset: x * 4, as: UInt32.self)
                let (red, green, blue) = (pixel >> 16 & 0xFF, pixel >> 8 & 0xFF, pixel & 0xFF)
                if red != green || green != blue { colored += 1 }
                levels.insert(green)
            }
        }
        #expect(colored == 0)
        #expect(levels.count > 1)
        await offscreen.player.shutdown()
    }

    /// 8-bit R'G'B' of the pattern at luma sample (`x`, `y`), upsampling chroma bilinearly from co-sited samples.
    static func patternRGB(x: Int, y: Int, horizontalFactor: Int) -> SIMD3<Int> {
        func chroma(_ column: Int) -> SIMD2<Double> { column.isMultiple(of: 2) ? [80, 176] : [176, 80] }
        let position = Double(x) / Double(horizontalFactor)
        let left = Int(position.rounded(.down))
        let weight = position - Double(left)
        let cbcr = chroma(left) * (1 - weight) + chroma(left + 1) * weight
        let luma = (Double(60 + y / 2) - 16) / 219
        let (cb, cr) = ((cbcr.x - 128) / 224, (cbcr.y - 128) / 224)
        let rgb = SIMD3(luma + 1.5748 * cr, luma - 0.187_324 * cb - 0.468_124 * cr, luma + 1.8556 * cb)
        return SIMD3((rgb.clamped(lowerBound: .zero, upperBound: .one) * 255).rounded(.toNearestOrEven))
    }
}
