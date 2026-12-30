import CoreVideo
import dav1d
import FlowDiagnostics
import FlowMedia
import FlowModuleAPI
import IOSurface
import Synchronization

/// IOSurface-backed buffers dav1d decodes into through its `Dav1dPicAllocator`, so frames reach the display without a
/// copy (docs/architecture/engine.md#decoding).
///
/// Buffers have the track's picture size; extended pixels on the right and bottom give the room dav1d's `picture.h`
/// asks for: planes 128 pixels wide and high at least, then 64 bytes it may read past each. A buffer stays locked while
/// dav1d references it and returns to the pool once dav1d and the display let go.
// @unchecked: immutable after init but `failure`, which is atomic. dav1d calls `allocate` on the thread calling its API
// (Video decode) and `release` from any of its threads.
final class PicturePool: @unchecked Sendable {
    /// Why `allocate` refused a picture; the decode thread turns it into an error.
    enum Failure: UInt8 {
        case none = 0
        case layout
        case size
        case exhausted
        case allocation
    }

    let pictureSize: PixelSize
    private let layout: Dav1dPixelLayout
    private let bitsPerComponent: Int32
    private let pool: PixelBufferPool
    private let isPlanar: Bool
    private let failureCode = Atomic<UInt8>(Failure.none.rawValue)
    /// The latest refusal; `.none` until `allocate` refuses a picture.
    var failure: Failure { Failure(rawValue: failureCode.load(ordering: .relaxed)) ?? .none }

    /// Pixels dav1d may write past the picture: it decodes whole blocks up to multiples of 128.
    static let alignment = 128
    /// `DAV1D_PICTURE_ALIGNMENT`: plane and row alignment, and bytes dav1d may read past a plane.
    static let padding = 64

    /// Control plane. Checks one buffer against dav1d's layout rules, so `allocate` needs no checks.
    /// - Parameter surfaces: Most buffers alive at once; asking for more is an error, not a new allocation.
    init(layout pixelFormat: VideoPixelFormat, range: ColorRange, size: PixelSize, surfaces: Int) throws(Dav1dError) {
        guard let layout = Self.dav1dLayout(pixelFormat), !size.isEmpty else {
            throw .unsupported("no dav1d layout for \(pixelFormat)")
        }
        let aligned = PixelSize(width: Self.aligned(size.width), height: Self.aligned(size.height))
        do {
            pool = try PixelBufferPool(
                pixelFormat: pixelFormat, range: range, size: size, allocationThreshold: surfaces,
                // Two more rows than aligned: room for the overread past the last plane (at least 64 bytes each).
                extendedPixels: (aligned.width - size.width, aligned.height - size.height + 2),
                alignment: Self.padding
            )
        } catch {
            throw .unsupported(error.description)
        }
        self.layout = layout
        bitsPerComponent = Int32(pixelFormat.bitDepth)
        pictureSize = size
        isPlanar = pixelFormat.planeLayout != .luma
        try check(pixelFormat, aligned: aligned)
    }

    /// The `Dav1dPicAllocator` of `Dav1dSettings`; `self` must outlive the decoder.
    var allocator: Dav1dPicAllocator {
        Dav1dPicAllocator(
            cookie: Unmanaged.passUnretained(self).toOpaque(),
            alloc_picture_callback: Self.allocatePicture,
            release_picture_callback: Self.releasePicture
        )
    }

    /// The dav1d layout `pixelFormat` stores; `nil` for layouts dav1d does not write (bi-planar, samples in the high
    /// bits).
    static func dav1dLayout(_ pixelFormat: VideoPixelFormat) -> Dav1dPixelLayout? {
        switch (pixelFormat.planeLayout, pixelFormat.chromaSubsampling) {
        case (.luma, _) where pixelFormat.bitDepth == 8 || pixelFormat.alignment == .low: DAV1D_PIXEL_LAYOUT_I400
        case (.triPlanar, .yuv420?) where pixelFormat.bitDepth == 8 || pixelFormat.alignment == .low: DAV1D_PIXEL_LAYOUT_I420
        case (.triPlanar, .yuv422?) where pixelFormat.bitDepth == 8 || pixelFormat.alignment == .low: DAV1D_PIXEL_LAYOUT_I422
        case (.triPlanar, .yuv444?) where pixelFormat.bitDepth == 8 || pixelFormat.alignment == .low: DAV1D_PIXEL_LAYOUT_I444
        // RGB: G, B, R where 4:4:4 has Y', Cb, Cr.
        case (.triPlanar, nil) where pixelFormat.bitDepth == 8 || pixelFormat.alignment == .low: DAV1D_PIXEL_LAYOUT_I444
        default: nil
        }
    }

    private static func aligned(_ value: Int) -> Int {
        (value + alignment - 1) / alignment * alignment
    }

    /// dav1d's rules for every buffer of the pool, checked on one, since all have its strides: aligned planes and rows, Cb
    /// and Cr sharing a stride, and each plane's aligned size plus the padding before the next plane or the end of the surface.
    private func check(_ pixelFormat: VideoPixelFormat, aligned: PixelSize) throws(Dav1dError) {
        guard case .buffer(let buffer) = pool.makeBuffer(), let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue(),
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
            throw .unsupported("no IOSurface-backed \(pixelFormat) buffer")
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let start = UInt(bitPattern: IOSurfaceGetBaseAddress(surface))
        let end = start + UInt(IOSurfaceGetAllocSize(surface))
        let planes = planes(of: buffer)
        for (index, plane) in planes.enumerated() {
            let size = pixelFormat.planeSize(index, for: aligned)
            let rowBytes = size.width * pixelFormat.bytesPerSample
            let base = UInt(bitPattern: plane.base)
            let limit = index + 1 < planes.count ? UInt(bitPattern: planes[index + 1].base) : end
            guard base.isMultiple(of: UInt(Self.padding)), plane.stride.isMultiple(of: Self.padding), plane.stride >= rowBytes,
                  base + UInt(plane.stride * size.height + Self.padding) <= limit else {
                throw .unsupported("\(pixelFormat) buffer of \(pictureSize.width)×\(pictureSize.height) breaks dav1d's plane layout")
            }
        }
        guard planes.count < 3 || planes[1].stride == planes[2].stride else { throw .unsupported("Cb and Cr strides differ") }
    }

    /// Base address and bytes per row of each plane of a locked buffer; luma-only buffers are not planar.
    private func planes(of buffer: CVPixelBuffer) -> [(base: UnsafeMutableRawPointer?, stride: Int)] {
        guard isPlanar else { return [(CVPixelBufferGetBaseAddress(buffer), CVPixelBufferGetBytesPerRow(buffer))] }
        return (0..<CVPixelBufferGetPlaneCount(buffer)).map {
            (CVPixelBufferGetBaseAddressOfPlane(buffer, $0), CVPixelBufferGetBytesPerRowOfPlane(buffer, $0))
        }
    }

    typealias Allocate = @convention(c) (UnsafeMutablePointer<Dav1dPicture>?, UnsafeMutableRawPointer?) -> Int32
    typealias Release = @convention(c) (UnsafeMutablePointer<Dav1dPicture>?, UnsafeMutableRawPointer?) -> Void

    private static let allocatePicture: Allocate = { picture, cookie in
        guard let picture, let cookie else { return -EINVAL }
        return Unmanaged<PicturePool>.fromOpaque(cookie).takeUnretainedValue().allocate(picture)
    }

    /// Points `picture`'s planes at a pooled buffer, locked until dav1d releases the picture.
    private func allocate(_ picture: UnsafeMutablePointer<Dav1dPicture>) -> Int32 {
        let parameters = picture.pointee.p
        guard parameters.layout == layout, parameters.bpc == bitsPerComponent else { return refuse(.layout) }
        // Superres and frame size overrides change the picture size; buffers have the track's.
        guard Int(parameters.w) == pictureSize.width, Int(parameters.h) == pictureSize.height else { return refuse(.size) }

        let buffer: CVPixelBuffer
        switch pool.makeBuffer() {
        case .buffer(let made): buffer = made
        case .exhausted: return refuse(.exhausted)
        case .failed: return refuse(.allocation)
        }
        // Exception to docs/architecture/engine.md#zero-copy: the CPU decoder writes the pixels, so the buffer is locked
        // while dav1d holds it (scripts/zero-copy-allowlist).
        FlowMetrics.increment(.cpuPixelAccess)
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return refuse(.allocation) }
        if isPlanar {
            picture.pointee.data = (
                CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
                CVPixelBufferGetBaseAddressOfPlane(buffer, 1),
                CVPixelBufferGetBaseAddressOfPlane(buffer, 2)
            )
            picture.pointee.stride = (CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), CVPixelBufferGetBytesPerRowOfPlane(buffer, 1))
        } else {
            picture.pointee.data = (CVPixelBufferGetBaseAddress(buffer), nil, nil)
            picture.pointee.stride = (CVPixelBufferGetBytesPerRow(buffer), 0)
        }
        picture.pointee.allocator_data = Unmanaged.passRetained(buffer).toOpaque()
        return 0
    }

    private func refuse(_ reason: Failure) -> Int32 {
        failureCode.store(reason.rawValue, ordering: .relaxed)
        return reason == .exhausted || reason == .allocation ? -ENOMEM : -EINVAL
    }

    /// dav1d let go of the picture: any of its threads.
    private static let releasePicture: Release = { picture, _ in
        guard let opaque = picture?.pointee.allocator_data else { return }
        let buffer = Unmanaged<CVPixelBuffer>.fromOpaque(opaque).takeRetainedValue()
        CVPixelBufferUnlockBaseAddress(buffer, [])
    }

    /// The pixel buffer behind a picture `allocate` filled.
    static func pixelBuffer(of picture: Dav1dPicture) -> CVPixelBuffer? {
        picture.allocator_data.map { Unmanaged<CVPixelBuffer>.fromOpaque($0).takeUnretainedValue() }
    }
}
