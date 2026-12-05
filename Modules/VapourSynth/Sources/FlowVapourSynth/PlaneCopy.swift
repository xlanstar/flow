import CoreVideo
import CVapourSynth
import Darwin
import FlowMedia
import FlowModuleAPI

/// Copies pixels between IOSurface-backed buffers and `VSFrame`s: VapourSynth allocates its frames itself and cannot use
/// outside memory, so each end of a segment copies once (an exception to docs/architecture/engine.md#zero-copy).
enum PlaneCopy {
    /// Copies `buffer`, of `layout` and `size`, into `frame`, VapourSynth's YUV format of the same bit depth and
    /// subsampling: three-plane rows as they are; bi-planar CbCr split into two planes, samples in the high bits
    /// shifted down, so a decoder's layout needs no conversion before.
    static func copy(
        _ buffer: CVPixelBuffer, layout: VideoPixelFormat, size: PixelSize, into frame: OpaquePointer, api: UnsafePointer<VSAPI>
    ) throws(VapourSynthError) {
        try checkSize(buffer, layout: layout, size: size)
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { throw .call("cannot read the input frame") }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let shift = layout.alignment == .high ? layout.bytesPerSample * 8 - layout.bitDepth : 0
        for plane in 0..<layout.planeLayout.planeCount {
            let planeSize = layout.planeSize(plane, for: size)
            guard let source = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { throw .call("the input has no plane \(plane)") }
            let sourceStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
            if layout.planeLayout.components(ofPlane: plane) == 1 {
                let target = try Plane(frame, plane, api: api)
                if shift == 0 {
                    copyRows(
                        from: source,
                        stride: sourceStride,
                        to: target.base,
                        stride: target.stride,
                        rows: (planeSize.height, bytes: planeSize.width * layout.bytesPerSample)
                    )
                } else {
                    split(source, stride: sourceStride, size: planeSize, shift: shift, into: [target])
                }
            } else {
                let targets = try [Plane(frame, 1, api: api), Plane(frame, 2, api: api)]
                if layout.bytesPerSample == 1 {
                    split8(source, stride: sourceStride, size: planeSize, into: targets[0], targets[1])
                } else {
                    split(source, stride: sourceStride, size: planeSize, shift: shift, into: targets)
                }
            }
        }
    }

    /// Copies `frame` into `buffer`, both three-plane `layout` of `size`: VapourSynth's R, G, B planes into G, B, R for
    /// an RGB layout.
    static func copy(
        _ frame: OpaquePointer, into buffer: CVPixelBuffer, layout: VideoPixelFormat, size: PixelSize, api: UnsafePointer<VSAPI>
    ) throws(VapourSynthError) {
        try checkSize(buffer, layout: layout, size: size)
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw .call("cannot write the output frame") }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        for plane in 0..<3 {
            let sourcePlane = layout.colorModel == .rgb ? (plane + 1) % 3 : plane
            let planeSize = layout.planeSize(plane, for: size)
            guard let target = CVPixelBufferGetBaseAddressOfPlane(buffer, plane),
                  let source = api.pointee.getReadPtr(frame, Int32(sourcePlane)) else {
                throw .call("the output has no plane \(sourcePlane)")
            }
            copyRows(
                from: source, stride: api.pointee.getStride(frame, Int32(sourcePlane)),
                to: target, stride: CVPixelBufferGetBytesPerRowOfPlane(buffer, plane),
                rows: (planeSize.height, bytes: planeSize.width * layout.bytesPerSample)
            )
        }
    }

    private static func checkSize(_ buffer: CVPixelBuffer, layout: VideoPixelFormat, size: PixelSize) throws(VapourSynthError) {
        let actual = PixelSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        guard actual == size, VideoPixelFormat(cvPixelFormat: CVPixelBufferGetPixelFormatType(buffer)) == layout else {
            let name = VideoPixelFormat(cvPixelFormat: CVPixelBufferGetPixelFormatType(buffer))?.name ?? "unknown"
            throw .inputChanged("\(name) \(actual.width)×\(actual.height) instead of \(layout) \(size.width)×\(size.height)")
        }
    }

    /// A writable plane of a `VSFrame`.
    private struct Plane {
        let base: UnsafeMutableRawPointer
        let stride: Int

        init(_ frame: OpaquePointer, _ plane: Int, api: UnsafePointer<VSAPI>) throws(VapourSynthError) {
            guard let base = api.pointee.getWritePtr(frame, Int32(plane)) else { throw .call("the input frame has no plane \(plane)") }
            self.base = UnsafeMutableRawPointer(base)
            stride = api.pointee.getStride(frame, Int32(plane))
        }
    }

    private static func copyRows(
        from source: UnsafeRawPointer, stride sourceStride: Int, to target: UnsafeMutableRawPointer, stride targetStride: Int,
        rows: (count: Int, bytes: Int)
    ) {
        let (rows, bytes) = rows
        if sourceStride == targetStride {
            memcpy(target, source, sourceStride * (rows - 1) + bytes)
            return
        }
        for row in 0..<rows {
            memcpy(target + row * targetStride, source + row * sourceStride, bytes)
        }
    }

    /// 8-bit interleaved CbCr into two planes.
    private static func split8(_ source: UnsafeRawPointer, stride: Int, size: PixelSize, into cb: Plane, _ cr: Plane) {
        for row in 0..<size.height {
            let pairs = (source + row * stride).assumingMemoryBound(to: UInt8.self)
            let cbRow = (cb.base + row * cb.stride).assumingMemoryBound(to: UInt8.self)
            let crRow = (cr.base + row * cr.stride).assumingMemoryBound(to: UInt8.self)
            for column in 0..<size.width {
                cbRow[column] = pairs[2 * column]
                crRow[column] = pairs[2 * column + 1]
            }
        }
    }

    /// 16-bit samples, one or two interleaved per pixel, into `targets`, shifted right by `shift`.
    private static func split(_ source: UnsafeRawPointer, stride: Int, size: PixelSize, shift: Int, into targets: [Plane]) {
        let count = targets.count
        for row in 0..<size.height {
            let samples = (source + row * stride).assumingMemoryBound(to: UInt16.self)
            for (component, target) in targets.enumerated() {
                let output = (target.base + row * target.stride).assumingMemoryBound(to: UInt16.self)
                for column in 0..<size.width {
                    output[column] = samples[count * column + component] >> shift
                }
            }
        }
    }
}
