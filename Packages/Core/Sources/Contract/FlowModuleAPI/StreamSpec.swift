public import FlowMedia

/// The picture of a stream's frames; the Display Graph compiles for it.
public struct StreamSpec: Sendable, Equatable {
    /// Stored orientation.
    public var size: PixelSize
    public var pixelFormat: VideoPixelFormat
    public var color: ColorInfo
    /// Static HDR metadata; `nil` if the stream signals none.
    public var hdr: HDRMetadata?
    public var geometry: FrameGeometry
    /// Nominal; only for read-ahead estimates and display pacing, so plans do not depend on it.
    public var frameRate: FrameRate?

    public init(
        size: PixelSize,
        pixelFormat: VideoPixelFormat,
        color: ColorInfo,
        hdr: HDRMetadata? = nil,
        geometry: FrameGeometry,
        frameRate: FrameRate? = nil
    ) {
        self.size = size
        self.pixelFormat = pixelFormat
        self.color = color
        self.hdr = hdr
        self.geometry = geometry
        self.frameRate = frameRate
    }

    /// Frames of `video` decoded as `pixelFormat` (the decoder's `outputFormat`).
    public init(video: VideoFormat, pixelFormat: VideoPixelFormat) {
        self.init(
            size: video.size,
            pixelFormat: pixelFormat,
            color: video.color,
            hdr: video.hdr,
            geometry: video.geometry,
            frameRate: video.frameRate
        )
    }
}
