public import CoreVideo
public import FlowMedia

/// Decoded picture moved between decoder, `FrameQueue`, and Display Graph without touching pixels.
// CVPixelBuffer is not Sendable; it is read-only after creation, so sharing is safe. Drop @unchecked once CoreVideo marks it Sendable.
// Fields are ordered to pack (stride 56, not 64): `FrameQueue` copies every frame. `fields` fits `color`'s tail padding.
public struct VideoFrame: @unchecked Sendable {
    /// Always IOSurface-backed.
    public let pixelBuffer: CVPixelBuffer
    public let pts: MediaTime
    /// Seek generation; the core drops frames whose generation is not current.
    public let generation: UInt32
    public let duration: MediaTime
    public let geometry: FrameGeometry
    public let color: ColorInfo
    /// Progressive, or interlaced and in which order; decoders that cannot tell leave it progressive.
    public let fields: FrameFields

    public init(
        pixelBuffer: CVPixelBuffer,
        pts: MediaTime,
        duration: MediaTime,
        color: ColorInfo,
        geometry: FrameGeometry,
        generation: UInt32,
        fields: FrameFields = .progressive
    ) {
        self.pixelBuffer = pixelBuffer
        self.pts = pts
        self.duration = duration
        self.color = color
        self.geometry = geometry
        self.generation = generation
        self.fields = fields
    }
}
