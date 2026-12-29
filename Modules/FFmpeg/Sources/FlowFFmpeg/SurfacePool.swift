import CoreVideo
import FlowDiagnostics
import FlowMedia
import FlowModuleAPI
import IOSurface
import libavcodec
import libavutil
import Synchronization

/// IOSurface-backed buffers libavcodec decodes into through `get_buffer2`, so frames reach the display without a copy
/// (docs/architecture/engine.md#decoding).
///
/// Buffers have the track's picture size; extended pixels on the right and bottom give the room
/// `avcodec_align_dimensions2` asks for (coded size, edge overreads). A buffer stays locked while libavcodec references
/// it and returns to the pool once libavcodec and the display let go.
// @unchecked: immutable after init but `failure`, which is atomic. libavcodec calls `fill` from its frame threads, one at
// a time.
final class SurfacePool: @unchecked Sendable {
    /// Why `fill` refused a frame; the decode thread turns it into an error.
    enum Failure: UInt8 {
        case none = 0
        case pixelFormat
        case size
        case exhausted
        case allocation
    }

    let pictureSize: PixelSize
    /// Largest aligned size a frame may need (`avcodec_align_dimensions2`).
    private let capacity: PixelSize
    private let pool: PixelBufferPool
    /// libavcodec pixel formats that are `layout` (e.g. `yuv420p` and `yuvj420p`).
    private let pixelFormats: [Int32]
    private let planeCount: Int
    private let failureCode = Atomic<UInt8>(Failure.none.rawValue)
    /// The latest refusal; `.none` until `fill` refuses a frame.
    var failure: Failure { Failure(rawValue: failureCode.load(ordering: .relaxed)) ?? .none }

    /// Control plane.
    /// - Parameter surfaces: Most buffers alive at once; asking for more is an error, not a new allocation.
    init(
        layout: VideoPixelFormat,
        range: ColorRange,
        size: PixelSize,
        codec: UnsafePointer<AVCodec>,
        surfaces: Int
    ) throws(FFmpegError) {
        let pixelFormats = Self.pixelFormats(of: layout)
        guard let first = pixelFormats.first else { throw .unsupported("no libavcodec pixel format for \(layout)") }
        let capacity = try Self.alignedSize(size, codec: codec, pixelFormat: first)
        do {
            pool = try PixelBufferPool(
                pixelFormat: layout, range: range, size: size, allocationThreshold: surfaces,
                // Two more rows than aligned: room for the overread past each plane libavcodec's own pool leaves
                // (16 + STRIDE_ALIGN - 1 bytes, get_buffer.c).
                extendedPixels: (capacity.width - size.width, capacity.height - size.height + 2),
                // STRIDE_ALIGN is 16 on arm64; 64 also suits Metal and cache lines.
                alignment: 64
            )
        } catch {
            throw .unsupported(error.description)
        }
        pictureSize = size
        self.capacity = capacity
        self.pixelFormats = pixelFormats
        planeCount = layout.planeLayout.planeCount
    }

    /// Every libavcodec pixel format whose layout is `layout`.
    static func pixelFormats(of layout: VideoPixelFormat) -> [Int32] {
        var formats: [Int32] = []
        var descriptor = av_pix_fmt_desc_next(nil)
        while let current = descriptor {
            let format = av_pix_fmt_desc_get_id(current)
            if VideoPixelFormat(format) == layout { formats.append(format.rawValue) }
            descriptor = av_pix_fmt_desc_next(current)
        }
        return formats
    }

    /// `size` rounded up to the largest coding block (64, HEVC and VP9), then aligned as libavcodec's own pool would.
    private static func alignedSize(
        _ size: PixelSize,
        codec: UnsafePointer<AVCodec>,
        pixelFormat: Int32
    ) throws(FFmpegError) -> PixelSize {
        var context = avcodec_alloc_context3(codec)
        guard let pointer = context else { throw .outOfMemory }
        defer { avcodec_free_context(&context) }
        pointer.pointee.pix_fmt = AVPixelFormat(rawValue: pixelFormat)
        var width = Int32((size.width + 63) & ~63)
        var height = Int32((size.height + 63) & ~63)
        withUnsafeTemporaryAllocation(of: Int32.self, capacity: Int(AV_NUM_DATA_POINTERS)) { align in
            avcodec_align_dimensions2(pointer, &width, &height, align.baseAddress)
        }
        return PixelSize(width: Int(width), height: Int(height))
    }

    typealias GetBuffer = @convention(c) (UnsafeMutablePointer<AVCodecContext>?, UnsafeMutablePointer<AVFrame>?, Int32) -> Int32

    /// libavcodec's `get_buffer2`; `opaque` of the codec context is the pool.
    static let getBuffer: GetBuffer = { context, frame, _ in
        guard let context, let frame, let opaque = context.pointee.opaque else { return -EINVAL }
        return Unmanaged<SurfacePool>.fromOpaque(opaque).takeUnretainedValue().fill(frame, context: context)
    }

    /// Points `frame`'s planes at a pooled buffer, locked until libavcodec frees the frame's `buf[0]`.
    private func fill(_ frame: UnsafeMutablePointer<AVFrame>, context: UnsafeMutablePointer<AVCodecContext>) -> Int32 {
        guard pixelFormats.contains(frame.pointee.format) else { return refuse(.pixelFormat) }
        var width = frame.pointee.width
        var height = frame.pointee.height
        withUnsafeTemporaryAllocation(of: Int32.self, capacity: Int(AV_NUM_DATA_POINTERS)) { align in
            avcodec_align_dimensions2(context, &width, &height, align.baseAddress)
        }
        guard width <= capacity.width, height <= capacity.height else { return refuse(.size) }

        let buffer: CVPixelBuffer
        switch pool.makeBuffer() {
        case .buffer(let made): buffer = made
        case .exhausted: return refuse(.exhausted)
        case .failed: return refuse(.allocation)
        }
        // Exception to docs/architecture/engine.md#zero-copy: the CPU decoder writes the pixels, so the buffer is locked
        // while libavcodec holds it (scripts/zero-copy-allowlist).
        FlowMetrics.increment(.cpuPixelAccess)
        guard let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue(),
              CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return refuse(.allocation) }
        let base = IOSurfaceGetBaseAddress(surface)
        let owner = Unmanaged.passRetained(buffer)
        guard let reference = av_buffer_create(
            base.assumingMemoryBound(to: UInt8.self), IOSurfaceGetAllocSize(surface), Self.release, owner.toOpaque(), 0
        ) else {
            owner.release()
            CVPixelBufferUnlockBaseAddress(buffer, [])
            return -ENOMEM
        }
        frame.pointee.buf.0 = reference
        // `data` and `linesize` are fixed arrays inside the C struct; `extended_data` must point at `data`.
        let raw = UnsafeMutableRawPointer(frame)
        let data = (raw + Self.dataOffset).assumingMemoryBound(to: UnsafeMutablePointer<UInt8>?.self)
        let linesize = (raw + Self.linesizeOffset).assumingMemoryBound(to: Int32.self)
        for plane in 0..<Int(AV_NUM_DATA_POINTERS) {
            let present = plane < planeCount
            data[plane] = present ? CVPixelBufferGetBaseAddressOfPlane(buffer, plane)?.assumingMemoryBound(to: UInt8.self) : nil
            linesize[plane] = present ? Int32(CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)) : 0
        }
        frame.pointee.extended_data = data
        return 0
    }

    // swiftlint:disable:next force_unwrapping - Stored C struct fields always have an offset.
    private static let dataOffset = MemoryLayout<AVFrame>.offset(of: \AVFrame.data)!
    // swiftlint:disable:next force_unwrapping - Stored C struct fields always have an offset.
    private static let linesizeOffset = MemoryLayout<AVFrame>.offset(of: \AVFrame.linesize)!

    private func refuse(_ reason: Failure) -> Int32 {
        failureCode.store(reason.rawValue, ordering: .relaxed)
        return reason == .exhausted ? -ENOMEM : -EINVAL
    }

    /// `av_buffer_create`'s free callback: libavcodec let go of the buffer.
    private static let release: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UInt8>?) -> Void = { opaque, _ in
        guard let opaque else { return }
        let buffer = Unmanaged<CVPixelBuffer>.fromOpaque(opaque).takeRetainedValue()
        CVPixelBufferUnlockBaseAddress(buffer, [])
    }

    /// The pixel buffer behind a frame `fill` gave buffers to.
    static func pixelBuffer(of frame: UnsafeMutablePointer<AVFrame>) -> CVPixelBuffer? {
        guard let reference = frame.pointee.buf.0, let opaque = av_buffer_get_opaque(reference) else { return nil }
        return Unmanaged<CVPixelBuffer>.fromOpaque(opaque).takeUnretainedValue()
    }
}

extension VideoPixelFormat {
    /// The layout of libavcodec's `format`, matched by properties; `nil` for formats Flow does not describe (packed RGB,
    /// alpha, big-endian, packed, or hardware).
    init?(_ format: AVPixelFormat) {
        guard let descriptor = av_pix_fmt_desc_get(format)?.pointee else { return nil }
        let excluded = AV_PIX_FMT_FLAG_BE | AV_PIX_FMT_FLAG_PAL | AV_PIX_FMT_FLAG_HWACCEL
            | AV_PIX_FMT_FLAG_ALPHA | AV_PIX_FMT_FLAG_BAYER | AV_PIX_FMT_FLAG_FLOAT | AV_PIX_FMT_FLAG_XYZ | AV_PIX_FMT_FLAG_BITSTREAM
        guard descriptor.flags & UInt64(excluded) == 0 else { return nil }
        let isRGB = descriptor.flags & UInt64(AV_PIX_FMT_FLAG_RGB) != 0
        let components = (descriptor.comp.0, descriptor.comp.1, descriptor.comp.2)
        // RGB's components are R, G, B; planar GBR stores G, B, R where Y', Cb, Cr go.
        let (luma, cb, cr) = isRGB ? (components.1, components.2, components.0) : components
        let layout: PlaneLayout
        switch descriptor.nb_components {
        case 1 where !isRGB: layout = .luma
        case 3 where cb.depth == luma.depth && cr.depth == luma.depth:
            if luma.plane == 0, cb.plane == 1, cr.plane == 2 {
                layout = .triPlanar
            } else if luma.plane == 0, cb.plane == 1, cr.plane == 1, !isRGB {
                layout = .biPlanar
            } else {
                return nil
            }
        default: return nil
        }
        let depth = Int(luma.depth)
        let sampleBits = Int(luma.step) * 8
        let alignment: SampleAlignment? = luma.shift == 0 ? .low : Int(luma.shift) + depth == sampleBits ? .high : nil
        let subsampling: ChromaSubsampling?
        switch (layout, descriptor.log2_chroma_w, descriptor.log2_chroma_h) {
        case (.luma, _, _): subsampling = nil
        case (_, 1, 1): subsampling = .yuv420
        case (_, 1, 0): subsampling = .yuv422
        case (_, 0, 0): subsampling = .yuv444
        default: return nil
        }
        // A full byte has no alignment, so the 8-bit layouts match either.
        guard let match = Self.allCases.first(where: {
            $0.planeLayout == layout && $0.colorModel == (isRGB ? .rgb : .yCbCr)
                && (isRGB ? subsampling == .yuv444 && $0.chromaSubsampling == nil : $0.chromaSubsampling == subsampling)
                && $0.bitDepth == depth
                && $0.bytesPerSample * 8 == sampleBits && (depth == sampleBits || $0.alignment == alignment)
        }) else { return nil }
        self = match
    }
}
