public import CoreVideo
public import FlowMedia

/// IOSurface-backed, Metal-compatible buffers (docs/architecture/engine.md#zero-copy), at most `allocationThreshold`
/// alive at once: asking for more is refused, not a new allocation.
///
/// `makeBuffer` neither locks in Flow code nor allocates beyond CoreVideo's own, so decoders may call it per frame.
// @unchecked Sendable: immutable after init, and CVPixelBufferPool is thread-safe.
public struct PixelBufferPool: @unchecked Sendable {
    /// What `makeBuffer` got.
    public enum Allocation {
        case buffer(CVPixelBuffer)
        /// `allocationThreshold` buffers are alive.
        case exhausted
        /// CoreVideo's status, e.g. out of memory.
        case failed(CVReturn)
    }

    /// `CVPixelBufferPoolCreate` failed.
    public struct CreationError: Error, CustomStringConvertible {
        public let status: CVReturn

        public var description: String { "CVPixelBufferPoolCreate failed: \(status)" }
    }

    @usableFromInline let pool: CVPixelBufferPool
    /// `kCVPixelBufferPoolAllocationThresholdKey`.
    @usableFromInline let auxAttributes: CFDictionary

    /// Control plane. Buffers of `size` in `pixelFormat`, `extendedPixels` past the right and bottom edges, and with
    /// `alignment` bytes per row and plane alignment if given.
    public init(
        pixelFormat: VideoPixelFormat,
        range: ColorRange,
        size: PixelSize,
        allocationThreshold: Int,
        extendedPixels: (right: Int, bottom: Int) = (0, 0),
        alignment: Int? = nil
    ) throws(CreationError) {
        var attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: pixelFormat.cvPixelFormat(range: range),
            kCVPixelBufferWidthKey: size.width,
            kCVPixelBufferHeightKey: size.height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        if extendedPixels != (0, 0) {
            attributes[kCVPixelBufferExtendedPixelsRightKey] = extendedPixels.right
            attributes[kCVPixelBufferExtendedPixelsBottomKey] = extendedPixels.bottom
        }
        if let alignment {
            attributes[kCVPixelBufferBytesPerRowAlignmentKey] = alignment
            attributes[kCVPixelBufferPlaneAlignmentKey] = alignment
        }
        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        guard status == kCVReturnSuccess, let pool else { throw CreationError(status: status) }
        self.pool = pool
        auxAttributes = [kCVPixelBufferPoolAllocationThresholdKey: allocationThreshold] as CFDictionary
    }

    /// Control plane. Buffers for frames of `spec`.
    public init(_ spec: StreamSpec, allocationThreshold: Int) throws(CreationError) {
        try self.init(pixelFormat: spec.pixelFormat, range: spec.color.range, size: spec.size, allocationThreshold: allocationThreshold)
    }

    /// A free buffer from the pool.
    @inlinable
    public func makeBuffer() -> Allocation {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, auxAttributes, &buffer)
        if let buffer { return .buffer(buffer) }
        return status == kCVReturnWouldExceedAllocationThreshold ? .exhausted : .failed(status)
    }
}
