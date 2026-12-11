public import FlowMedia
public import Foundation

// Built-in property and command names (mpv-style, docs/properties.md); `FlowController` holds their descriptors.

extension PropertyKey where Value == PlaybackState {
    public static var playbackState: Self { Self("playback.state") }
}

extension PropertyKey where Value == String? {
    /// mpv `path`: a file path for file URLs, otherwise the URL; set when loading starts.
    public static var playbackPath: Self { Self("playback.path") }
}

extension URL {
    /// The `playback.path` of loading this URL, e.g. to recognize the file a frontend opened.
    public var playbackPath: String { isFileURL ? path(percentEncoded: false) : absoluteString }
}

extension PropertyKey where Value == PlayerError? {
    /// Set exactly while `playback.state` is `.error`.
    public static var playbackError: Self { Self("playback.error") }
}

extension PropertyKey where Value == MediaTime {
    public static var playbackPosition: Self { Self("playback.position") }
}

extension PropertyKey where Value == MediaTime? {
    public static var playbackDuration: Self { Self("playback.duration") }
}

extension PropertyKey where Value == Bool {
    /// Whether `seek` can change the position: `false` without media, for a live stream, or a server without range
    /// requests.
    public static var playbackSeekable: Self { Self("playback.seekable") }
    /// User intent to pause, not the playback state.
    public static var playbackPaused: Self { Self("playback.paused") }
    public static var audioMute: Self { Self("audio.mute") }
    /// Loudness normalization (docs/architecture/audio.md#響度正規化).
    public static var audioNormalize: Self { Self("audio.normalize") }
    /// Passthrough to a receiver when the output supports it (docs/architecture/audio.md#passthrough).
    public static var audioPassthrough: Self { Self("audio.passthrough") }
    /// Seek bar thumbnails (`PlayerAPI.thumbnail`); off releases the thumbnail decoder.
    public static var windowThumbnails: Self { Self("window.thumbnails") }
}

extension PropertyKey where Value == Double {
    public static var playbackRate: Self { Self("playback.rate") }
    public static var audioVolume: Self { Self("audio.volume") }
    /// mpv `sub-delay`: seconds the subtitles show later; negative shows them earlier.
    public static var subDelay: Self { Self("sub.delay") }
    /// mpv `sub-scale`: subtitle font size factor.
    public static var subScale: Self { Self("sub.scale") }
}

extension PropertyKey where Value == [String] {
    /// mpv `protocol-list`: lowercased URL schemes the registered media sources open, sorted; `load` takes these and
    /// absolute paths.
    public static var playbackSchemes: Self { Self("playback.schemes") }
    /// Ids of the modules the user turned off; savable. The composition root registers and applies it, the core never
    /// reads it (docs/architecture/modules.md#啟用與停用).
    public static var modulesDisabled: Self { Self("modules.disabled") }
    /// Ids of the registered `scale` nodes in preference order, what `render.scale` takes besides `auto` and `bilinear`.
    public static var renderScalers: Self { Self("render.scalers") }
    /// Ids of the registered `tonemap` nodes in preference order, what `render.tonemap` takes besides `auto`, `system`,
    /// and `bt2390`.
    public static var renderToneMappers: Self { Self("render.tonemappers") }
    /// Ids of the registered `dither` nodes in preference order, what `render.dither` takes besides `auto`, `no`, and
    /// `ordered`.
    public static var renderDitherers: Self { Self("render.ditherers") }
    /// Names of imported user shaders to run, in order (mpv `glsl-shaders`); savable. FlowUserShaders registers it, the
    /// core never reads it (docs/architecture/modules.md#usershaders).
    public static var renderUserShaders: Self { Self("render.user-shaders") }
}

extension PropertyKey where Value == PropertyObject {
    /// `{parameter: value}` for the `//!PARAM`s of user shaders, each name for every shader that has it (mpv
    /// `glsl-shader-opts`); savable. FlowUserShaders registers it (docs/architecture/modules.md#usershaders).
    public static var renderUserShaderOpts: Self { Self("render.user-shader-opts") }
}

extension PropertyKey where Value == String {
    /// The `scale` node that resamples the picture: `auto` (the first offered), `bilinear` (none), or a node id of
    /// `render.scalers` (docs/architecture/rendering.md#hook-points).
    public static var renderScale: Self { Self("render.scale") }
    /// Who tone maps HDR: `auto` (the compositor where it can, else the graph), `system` (the compositor), `bt2390`
    /// (the graph's built-in curve), or a node id of `render.tonemappers` (docs/architecture/rendering.md#內建步驟).
    public static var renderToneMap: Self { Self("render.tonemap") }
    /// Dither into the drawable: `auto` (where the drawable has less precision than the picture), `no`, `ordered` (the
    /// built-in one), or a node id of `render.ditherers` (docs/architecture/rendering.md#內建步驟).
    public static var renderDither: Self { Self("render.dither") }
}

extension PropertyKey where Value == ScaleLight {
    /// The light a `scale` node resamples in (docs/architecture/rendering.md#內建步驟).
    public static var renderScaleLight: Self { Self("render.scale-light") }
}

/// Values of `render.scale-light`.
public enum ScaleLight: String, PropertyChoice, Sendable {
    /// mpv's defaults: sigmoid upscaling, linear downscaling; gamma for PQ and HLG, which sigmoid cannot hold and on
    /// which linear light rings.
    case auto
    case linear
    /// Linear light through a sigmoid curve (`sigmoid-upscaling`); linear for PQ and HLG.
    case sigmoid
    /// The source's transfer function.
    case gamma
}

extension PropertyKey where Value == VideoSync {
    /// What paces the video: `display-resample` (default) or `audio`.
    public static var videoSync: Self { Self("video.sync") }
}

/// Values of `video.sync`: what paces the video (docs/architecture/engine.md#時鐘與-av-同步).
public enum VideoSync: String, PropertyChoice, Sendable {
    /// The display's refreshes, with audio adjusting its speed to follow, when a cadence fits the played frame rate.
    case displayResample = "display-resample"
    /// The audio clock; frames are shown at the refresh nearest their time.
    case audio
}

extension PropertyKey where Value == [PropertyObject] {
    /// Frame Graph nodes in order, each `{type, bypass, …arguments}`: `type` an id of `render.node-types`, the rest its
    /// parameters. Entries of a type not registered stay, as do keys no parameter takes.
    public static var renderFrameNodes: Self { Self("render.frame-nodes") }
    /// Display Graph nodes, each `{type, bypass, …arguments}` as in `render.frame-nodes`; within a hook they run in this
    /// order, after the nodes modules register themselves (docs/architecture/rendering.md#節點類型與參數).
    public static var renderDisplayNodes: Self { Self("render.display-nodes") }
}

extension PropertyKey where Value == [PlayerNodeType] {
    /// The node types modules offer, what `render.frame-nodes` and `render.display-nodes` entries name; updated as
    /// modules start and stop.
    public static var renderNodeTypes: Self { Self("render.node-types") }
}

extension PropertyKey where Value == [PlayerModule] {
    /// Every module in preference order, updated as they start, stop, or fail; registered with `modules.disabled`.
    public static var modulesList: Self { Self("modules.list") }
}

extension PropertyKey where Value == [PlayerTrack] {
    /// mpv `track-list`: set before `fileLoaded`, again when `sub.track` switches; empty without media.
    public static var playbackTracks: Self { Self("playback.tracks") }
}

extension PropertyKey where Value == PixelSize? {
    /// From the track's geometry and `video.rotate`; independent of the window.
    public static var videoDisplaySize: Self { Self("video.display-size") }
}

extension PropertyKey where Value == Int? {
    /// mpv `sid`: 1-based among the file's subtitle tracks, `nil` off; the engine writes the track it actually shows
    /// (docs/architecture/subtitles.md).
    public static var subTrack: Self { Self("sub.track") }
}

extension PropertyKey where Value == Int {
    /// Normalized to 0..<360.
    public static var videoRotate: Self { Self("video.rotate") }
    /// Color adjustments (mpv `brightness`, `contrast`, `saturation`, `gamma`), -100...100, 0 neutral
    /// (docs/architecture/rendering.md#內建步驟).
    public static var videoBrightness: Self { Self("video.brightness") }
    public static var videoContrast: Self { Self("video.contrast") }
    public static var videoSaturation: Self { Self("video.saturation") }
    public static var videoGamma: Self { Self("video.gamma") }
    /// mpv `sub-pos`: where lines without an explicit position go, 0 (top of the picture) ... 100 (as authored).
    public static var subPos: Self { Self("sub.pos") }
    /// Sharpening after scaling, 0 (off) ... 100; savable. FlowEffects registers it, the core never reads it
    /// (docs/architecture/modules.md#effects).
    public static var renderSharpen: Self { Self("render.sharpen") }
}

extension CommandKey where Arguments == LoadRequest {
    /// Opens a URL, replacing the current media once it opens (docs/architecture/player-api.md#commandproperty-系統).
    public static var load: Self { Self("load") }
}

extension CommandKey where Arguments == SeekRequest {
    public static var seek: Self { Self("seek") }
}

extension CommandKey where Arguments == SetRequest {
    /// Sets a property from text (mpv `set`): decoded by the property's type, then normalized like `set(property:to:)`.
    public static var set: Self { Self("set") }
}

extension CommandKey where Arguments == AddRequest {
    /// Adds to a numeric property, then normalizes like `set` (mpv `add`).
    public static var add: Self { Self("add") }
}

extension CommandKey where Arguments == CycleRequest {
    /// Toggles a Bool property, moves a property with `choices` to the next one, wrapping around, or one with `steps`
    /// to the next step, stopping at the ends unless the descriptor wraps (mpv `cycle`).
    public static var cycle: Self { Self("cycle") }
}

extension CommandKey where Arguments == Void {
    /// Sets `playback.paused` to `false`; restarts from the beginning after the end.
    public static var play: Self { Self("play") }
    /// Sets `playback.paused` to `true`.
    public static var pause: Self { Self("pause") }
    /// Unloads the media.
    public static var stop: Self { Self("stop") }
}

extension CommandKey where Arguments == FrameStepRequest {
    /// mpv `frame-step`: pauses and shows the next or previous frame (docs/architecture/engine.md#逐幀).
    public static var frameStep: Self { Self("frame-step") }
}

/// Arguments of the `seek` command; the engine clamps the target to the media.
public struct SeekRequest: Sendable, Equatable {
    public enum Target: Sendable, Equatable {
        /// From the start of the media.
        case absolute(MediaTime)
        /// From the target of the seek in progress, else the position, so repeated seeks add up (mpv).
        case relative(MediaTime)
    }

    public var target: Target
    public var mode: SeekMode

    public init(to target: MediaTime, mode: SeekMode = .exact) {
        self.target = .absolute(target)
        self.mode = mode
    }

    /// Relative seek; a negative `offset` seeks backward.
    public init(by offset: MediaTime, mode: SeekMode = .exact) {
        target = .relative(offset)
        self.mode = mode
    }
}

/// Arguments of the `frame-step` command.
public struct FrameStepRequest: Sendable, Equatable {
    /// The next frame.
    public static let forward = FrameStepRequest(uncheckedFrames: 1)
    /// The previous frame.
    public static let backward = FrameStepRequest(uncheckedFrames: -1)

    /// Frames to step: 1 or -1; negative steps backward.
    public let frames: Int

    /// `nil` unless `frames` is 1 or -1.
    public init?(frames: Int) {
        guard frames == 1 || frames == -1 else { return nil }
        self.init(uncheckedFrames: frames)
    }

    private init(uncheckedFrames frames: Int) {
        self.frames = frames
    }
}

/// Arguments of the `load` command (mpv `loadfile`).
public struct LoadRequest: Sendable, Equatable {
    public var url: URL
    /// Written to `playback.paused` when loading starts: `false` (the default) plays the new file, `true` stops at its
    /// first frame.
    public var paused: Bool
    /// mpv `start`: where playback begins, clamped to the media; `nil` is the start. The first frame shown is the one at
    /// it, as after an exact seek.
    public var start: MediaTime?

    public init(_ url: URL, paused: Bool = false, start: MediaTime? = nil) {
        self.url = url
        self.paused = paused
        self.start = start
    }
}

/// Arguments of the `set` command.
public struct SetRequest: Sendable, Equatable {
    public var property: String
    /// As written: `yes` or `no` (also `true`, `false`), a number, a string or choice, or `no` (also `null`) for `nil` of an
    /// optional property (docs/architecture/player-api.md#commandproperty-系統).
    public var text: String

    public init(_ property: String, to text: String) {
        self.property = property
        self.text = text
    }
}

/// Arguments of the `add` command.
public struct AddRequest: Sendable, Equatable {
    public var property: String
    /// Must be integral for an integer property.
    public var amount: Double

    public init(_ property: String, by amount: Double) {
        self.property = property
        self.amount = amount
    }

    public init(_ key: PropertyKey<some Any>, by amount: Double) {
        self.init(key.name, by: amount)
    }
}

/// Arguments of the `cycle` command.
public struct CycleRequest: Sendable, Equatable {
    public enum Direction: Sendable {
        case up
        case down
    }

    public var property: String
    /// For steps; a Bool toggles either way.
    public var direction: Direction

    public init(_ property: String, _ direction: Direction = .up) {
        self.property = property
        self.direction = direction
    }

    public init(_ key: PropertyKey<some Any>, _ direction: Direction = .up) {
        self.init(key.name, direction)
    }
}
