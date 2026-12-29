public import CoreVideo
public import FlowMedia

// Subtitle decoding and rendering (docs/architecture/subtitles.md).

/// What a `SubtitleDecoder` emits, and so which `SubtitleRenderer` draws it.
public enum SubtitleKind: Sendable {
    /// `ASSEvent`s; text subtitles are all converted to ASS.
    case ass
    /// `BitmapEvent`s.
    case bitmap
}

public enum SubtitleEvent: Sendable {
    case ass(ASSEvent)
    case bitmap(BitmapEvent)

    public var pts: MediaTime {
        switch self {
        case .ass(let event): event.pts
        case .bitmap(let subtitle): subtitle.pts
        }
    }

    /// `nil`: until the next event.
    public var duration: MediaTime? {
        switch self {
        case .ass(let event): event.duration
        case .bitmap(let subtitle): subtitle.duration
        }
    }
}

public struct ASSEvent: Sendable {
    public var pts: MediaTime
    /// `nil`: until the next event.
    public var duration: MediaTime?
    /// Matroska event line `ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text`: what libavcodec emits and
    /// `ass_process_chunk` takes, so neither side converts.
    public var line: String

    public init(pts: MediaTime, duration: MediaTime?, line: String) {
        self.pts = pts
        self.duration = duration
        self.line = line
    }
}

public struct BitmapEvent: Sendable {
    public var pts: MediaTime
    /// `nil`: until the next event (always for PGS).
    public var duration: MediaTime?
    /// Coordinate space of `rects` (the PGS or VobSub picture size).
    public var canvasSize: PixelSize
    /// Empty clears the screen.
    public var rects: [BitmapRect]

    public init(pts: MediaTime, duration: MediaTime?, canvasSize: PixelSize, rects: [BitmapRect]) {
        self.pts = pts
        self.duration = duration
        self.canvasSize = canvasSize
        self.rects = rects
    }
}

/// One bitmap of a `BitmapEvent`: premultiplied BGRA rows of `stride` bytes.
public struct BitmapRect: Sendable {
    public var frame: PixelRect
    public var stride: Int
    public var pixels: [UInt8]

    public init(frame: PixelRect, stride: Int, pixels: [UInt8]) {
        self.frame = frame
        self.stride = stride
        self.pixels = pixels
    }
}

public protocol SubtitleDecoderFactory: Sendable {
    var id: String { get }
    func support(for format: SubtitleFormat) -> DecoderSupport
    /// Control plane. Throw to fall back to the next factory.
    func make(_ format: SubtitleFormat) throws -> any SubtitleDecoder
}

/// Every method after `make` runs on the Subtitle thread.
public protocol SubtitleDecoder: AnyObject {
    /// Stable after `make`; picks the renderer.
    var kind: SubtitleKind { get }
    /// Styles and script info of a text track; `nil` for bitmap subtitles.
    var assHeader: String? { get }
    /// Appends the packet's events, possibly none, to `events`, which the core empties and reuses, so a packet allocates no
    /// array. Throw only when decoding cannot go on (skip corrupt packets instead); the core then turns the track off.
    func decode(_ packet: Packet, into events: inout [SubtitleEvent]) throws
    /// Drops pending state (seek); keeps resources.
    func flush()
}

/// Where overlays go: the drawable and the picture in it, from the current `DisplayPlan`.
public struct OverlayTarget: Sendable, Equatable {
    /// Drawable size in pixels.
    public var size: PixelSize
    /// The picture inside the drawable (`DisplayPlan.Geometry.destination`); subtitles lay out against it.
    public var video: PixelRect

    public init(size: PixelSize, video: PixelRect) {
        self.size = size
        self.video = video
    }
}

/// The user's subtitle adjustments (`sub.scale`, `sub.pos`, docs/architecture/subtitles.md#adjustments); a renderer applies what
/// its format allows.
public struct SubtitleStyle: Sendable, Equatable {
    /// Font size factor; 1 keeps the script's size.
    public var scale: Double
    /// Where lines without an explicit position go: 100 at the bottom of the picture as authored, 0 at its top (mpv
    /// `sub-pos`).
    public var position: Int

    public static let `default` = SubtitleStyle(scale: 1, position: 100)

    public init(scale: Double, position: Int) {
        self.scale = scale
        self.position = position
    }
}

/// An image a `SubtitleRenderer` drew, composited over the video by the display runtime.
// @unchecked Sendable: `image` is not written after the renderer returns it.
public struct OverlayFrame: @unchecked Sendable {
    /// IOSurface-backed `kCVPixelFormatType_32BGRA`, premultiplied alpha, sRGB.
    public let image: CVPixelBuffer
    /// Where `image` goes in `target.size`.
    public let rect: PixelRect
    /// The target it was drawn for; scaled to the current output until a new frame arrives.
    public let target: OverlayTarget

    public init(image: CVPixelBuffer, rect: PixelRect, target: OverlayTarget) {
        self.image = image
        self.rect = rect
        self.target = target
    }

    /// Same image at the same place: what `SubtitleRenderer.render` returns when nothing changed.
    public func isSame(as other: OverlayFrame?) -> Bool {
        guard let other else { return false }
        return image === other.image && rect == other.rect && target == other.target
    }
}

public protocol SubtitleRendererFactory: Sendable {
    var id: String { get }
    func support(for kind: SubtitleKind) -> Bool
    /// Control plane. `attachments` carries embedded fonts.
    func make(assHeader: String?, attachments: [Attachment]) throws -> any SubtitleRenderer
}

/// Every method after `make` runs on the Subtitle thread; `render` may take tens of milliseconds, since the core
/// renders ahead of the display (docs/architecture/subtitles.md).
public protocol SubtitleRenderer: AnyObject {
    func add(_ event: SubtitleEvent)
    /// Drops every event (seek).
    func flush()
    /// What is visible at `time`; `nil` if nothing. Returns the very same `OverlayFrame` (same `image`) while the
    /// picture is unchanged, so the core skips it. Keep returned images alive and unmodified while referenced (e.g. a
    /// `CVPixelBufferPool`). A new `target` or `style` draws again.
    func render(at time: MediaTime, target: OverlayTarget, style: SubtitleStyle) -> OverlayFrame?
}
