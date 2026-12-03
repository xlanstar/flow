public import CoreGraphics
public import FlowMedia

/// Window content size for a video.
public enum VideoWindowSizing {
    /// One point per video pixel, scaled down to fit `maximum` and up to reach `minimum`, keeping the aspect ratio;
    /// `upscales` scales up to fill `maximum` too.
    /// - Parameter video: Upright display size (after rotation and pixel aspect ratio).
    public static func contentSize(
        for video: PixelSize,
        maximum: CGSize,
        minimum: CGSize = PlayerDesign.minimumContentSize,
        upscales: Bool = false
    ) -> CGSize {
        guard !video.isEmpty else { return minimum }
        let width = Double(video.width)
        let height = Double(video.height)
        var scale = min(upscales ? .infinity : 1, maximum.width / width, maximum.height / height)
        // Small videos grow until the control bar fits, unless that would overflow `maximum`.
        let grow = max(minimum.width / (width * scale), minimum.height / (height * scale), 1)
        scale = min(scale * grow, maximum.width / width, maximum.height / height)
        return CGSize(width: (width * scale).rounded(), height: (height * scale).rounded())
    }
}
