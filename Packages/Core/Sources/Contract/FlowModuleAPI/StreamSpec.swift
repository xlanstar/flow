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
    /// `VideoFormat.timeGrid`; like `frameRate`, plans do not depend on it. The core sets a Frame Graph segment's: its
    /// input's if it keeps the frame rate, else none.
    public var timeGrid: FrameRate?

    public init(
        size: PixelSize,
        pixelFormat: VideoPixelFormat,
        color: ColorInfo,
        hdr: HDRMetadata? = nil,
        geometry: FrameGeometry,
        frameRate: FrameRate? = nil,
        timeGrid: FrameRate? = nil
    ) {
        self.size = size
        self.pixelFormat = pixelFormat
        self.color = color
        self.hdr = hdr
        self.geometry = geometry
        self.frameRate = frameRate
        self.timeGrid = timeGrid
    }

    /// Frames of `video` decoded as `pixelFormat` (the decoder's `outputFormat`).
    public init(video: VideoFormat, pixelFormat: VideoPixelFormat) {
        self.init(
            size: video.size,
            pixelFormat: pixelFormat,
            color: video.color,
            hdr: video.hdr,
            geometry: video.geometry,
            frameRate: video.frameRate,
            timeGrid: video.timeGrid
        )
    }

    /// The rate display pacing follows: the grid frames' times fall on.
    public var pacingRate: FrameRate? { timeGrid ?? frameRate }
}
