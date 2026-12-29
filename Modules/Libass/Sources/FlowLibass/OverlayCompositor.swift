import CoreVideo
import FlowDiagnostics
import FlowMedia
import FlowModuleAPI
import libass

/// libass glyph bitmaps → one premultiplied BGRA `OverlayFrame` (docs/architecture/subtitles.md#rendering).
///
/// The image spans the target's width and the images' rows, rounded up to an eighth of the target height, so a few
/// sizes recur and each comes from its own `CVPixelBufferPool`; the overlay queue then holds bands instead of whole
/// targets. Subtitle thread only; the only CPU pixel writes in the overlay path, once per change.
final class OverlayCompositor {
    /// Pools kept, most recently used last; more sizes than this at once are rare (one band per position).
    static let poolCount = 3
    /// Seconds an idle buffer stays in its pool: longer than the gap between subtitles, so steady playback reuses them.
    static let bufferAge = 10.0

    private struct Pool {
        var size: PixelSize
        var pool: CVPixelBufferPool
    }

    private var pools: [Pool] = []

    /// `images` (libass's list) drawn into a fresh image for `target`; `nil` if every image is empty or allocation fails.
    func composite(_ images: UnsafeMutablePointer<ASS_Image>, target: OverlayTarget) -> OverlayFrame? {
        guard let band = Self.band(of: images, in: target.size), let buffer = makeBuffer(band.size) else { return nil }
        FlowMetrics.increment(.cpuPixelAccess)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        memset(base, 0, rowBytes * band.size.height)
        var image: UnsafeMutablePointer<ASS_Image>? = images
        while let current = image {
            Self.blend(current.pointee, into: base.assumingMemoryBound(to: UInt8.self), rowBytes: rowBytes, band: band)
            image = current.pointee.next
        }
        return OverlayFrame(image: buffer, rect: band, target: target)
    }

    /// The rectangle the image covers: full width, the images' rows rounded up to an eighth of the height.
    static func band(of images: UnsafeMutablePointer<ASS_Image>, in size: PixelSize) -> PixelRect? {
        var top = Int.max
        var bottom = Int.min
        var image: UnsafeMutablePointer<ASS_Image>? = images
        while let current = image {
            let value = current.pointee
            if value.w > 0, value.h > 0, value.color & 0xFF != 0xFF {
                top = min(top, max(Int(value.dst_y), 0))
                bottom = max(bottom, min(Int(value.dst_y) + Int(value.h), size.height))
            }
            image = value.next
        }
        guard top < bottom, size.width > 0 else { return nil }
        let unit = max((size.height + 7) / 8, 1)
        let height = min((bottom - top + unit - 1) / unit * unit, size.height)
        return PixelRect(x: 0, y: min(top, size.height - height), width: size.width, height: height)
    }

    /// Source over, premultiplied: libass's `color` is RGBA with transparency in its low byte, scaled by the bitmap's
    /// coverage.
    static func blend(_ image: ASS_Image, into base: UnsafeMutablePointer<UInt8>, rowBytes: Int, band: PixelRect) {
        let opacity = 255 &- (image.color & 0xFF)
        guard opacity > 0, let bitmap = image.bitmap else { return }
        let red = (image.color >> 24) & 0xFF
        let green = (image.color >> 16) & 0xFF
        let blue = (image.color >> 8) & 0xFF
        let x0 = max(Int(image.dst_x), 0)
        let x1 = min(Int(image.dst_x) + Int(image.w), band.width)
        let y0 = max(Int(image.dst_y), band.y)
        let y1 = min(Int(image.dst_y) + Int(image.h), band.y + band.height)
        guard x0 < x1, y0 < y1 else { return }
        let left = Int(image.dst_x)
        let opacities = SIMD4<UInt16>(repeating: UInt16(opacity))
        let color = SIMD4<UInt16>(UInt16(blue), UInt16(green), UInt16(red), 255)
        let colors = SIMD16<UInt16>(lowHalf: SIMD8(lowHalf: color, highHalf: color), highHalf: SIMD8(lowHalf: color, highHalf: color))
        // Values stay within 255 × 255, so wrapping arithmetic is exact; without overflow checks the compiler blends the
        // four channels at once (about 40% faster).
        for y in y0..<y1 {
            let source = bitmap + (y - Int(image.dst_y)) * Int(image.stride)
            let row = base + (y - band.y) * rowBytes
            var x = x0
            // Four pixels at a time in 16-bit lanes, skipping runs without coverage, which glyph boxes are mostly.
            while x + 4 <= x1 {
                let coverage = UnsafeRawPointer(source + (x - left)).loadUnaligned(as: SIMD4<UInt8>.self)
                if coverage != SIMD4() {
                    let a = div255(SIMD4<UInt16>(truncatingIfNeeded: coverage) &* opacities)
                    let alpha = SIMD16<UInt16>(
                        a[0], a[0], a[0], a[0], a[1], a[1], a[1], a[1], a[2], a[2], a[2], a[2], a[3], a[3], a[3], a[3]
                    )
                    let pixels = UnsafeMutableRawPointer(row + x * 4)
                    let old = SIMD16<UInt16>(truncatingIfNeeded: pixels.loadUnaligned(as: SIMD16<UInt8>.self))
                    let blended = div255(colors &* alpha &+ old &* (255 &- alpha))
                    pixels.storeBytes(of: SIMD16<UInt8>(truncatingIfNeeded: blended), as: SIMD16<UInt8>.self)
                }
                x += 4
            }
            for x in x..<x1 {
                let coverage = UInt32(source[x - left])
                guard coverage > 0 else { continue }
                let alpha = div255(coverage &* opacity)
                let rest = 255 &- alpha
                let pixel = row + x * 4
                pixel[0] = UInt8(truncatingIfNeeded: div255(blue &* alpha &+ UInt32(pixel[0]) &* rest))
                pixel[1] = UInt8(truncatingIfNeeded: div255(green &* alpha &+ UInt32(pixel[1]) &* rest))
                pixel[2] = UInt8(truncatingIfNeeded: div255(red &* alpha &+ UInt32(pixel[2]) &* rest))
                pixel[3] = UInt8(truncatingIfNeeded: div255(255 &* alpha &+ UInt32(pixel[3]) &* rest))
            }
        }
    }

    /// `value / 255` rounded, for `value` ≤ 255 × 255.
    @inline(__always)
    static func div255(_ value: UInt32) -> UInt32 {
        let biased = value &+ 128
        return (biased &+ (biased >> 8)) >> 8
    }

    /// `div255` per lane; 16 bits hold the intermediate for `value` ≤ 255 × 255.
    @inline(__always)
    static func div255<V: SIMD>(_ value: V) -> V where V.Scalar == UInt16 {
        let biased = value &+ 128
        return (biased &+ (biased &>> 8)) &>> 8
    }

    /// A buffer of `size` from its pool, made on first use; the least recently used pool goes when one more is needed.
    private func makeBuffer(_ size: PixelSize) -> CVPixelBuffer? {
        if let index = pools.firstIndex(where: { $0.size == size }) {
            let pool = pools.remove(at: index)
            pools.append(pool)
        } else {
            guard let pool = Self.makePool(size) else { return nil }
            if pools.count == Self.poolCount { pools.removeFirst() }
            pools.append(Pool(size: size, pool: pool))
        }
        guard let pool = pools.last?.pool else { return nil }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess else { return nil }
        return buffer
    }

    private static func makePool(_ size: PixelSize) -> CVPixelBufferPool? {
        let poolAttributes: [CFString: Any] = [kCVPixelBufferPoolMaximumBufferAgeKey: bufferAge]
        let bufferAttributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: size.width,
            kCVPixelBufferHeightKey: size.height,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, poolAttributes as CFDictionary, bufferAttributes as CFDictionary, &pool)
        return pool
    }
}
