public import FlowDiagnostics
public import FlowMedia

// Not Equatable: comparing whole reads costs binary size (docs/benchmark.md#binary-size) and only tests did it.
/// Counters since the player was created and the current media's formats, read on demand with `PlayerAPI.statistics`
/// (docs/architecture/player-api.md#statistics). Totals only grow, so subtract two reads for an interval.
public struct PlayerStatistics: Sendable {
    /// Engine counters across loads.
    public struct Playback: Sendable, Equatable {
        /// Frames `DisplayPipeline.render` committed to the presenter.
        public var framesRendered: UInt64
        /// Frames skipped by frame selection because a later one was due, or chosen and replaced before they were drawn;
        /// those in `framesHidden` excluded.
        public var framesDropped: UInt64
        /// Frames consumed without drawing while vsync stopped, e.g. the window occluded
        /// (docs/architecture/rendering.md#idle-and-stalls).
        public var framesHidden: UInt64
        /// Frames discarded because the frame queue was full.
        public var framesOverflowed: UInt64
        /// Frames the presenter reported on screen.
        public var framesPresented: UInt64
        /// Presented later than the steady presentation latency (docs/architecture/engine.md#clock-and-av-sync).
        public var framesLate: UInt64
        /// Audio callbacks that ran out of samples while playing.
        public var audioUnderruns: UInt64
        /// PCM frames discarded because the ring was full.
        public var audioOverflowFrames: UInt64
        /// Estimated delay from a vsync's expected presentation to on screen, in nanoseconds; 0 before the first
        /// presented frame.
        public var presentationLatency: Int64

        public init(
            framesRendered: UInt64 = 0,
            framesDropped: UInt64 = 0,
            framesHidden: UInt64 = 0,
            framesOverflowed: UInt64 = 0,
            framesPresented: UInt64 = 0,
            framesLate: UInt64 = 0,
            audioUnderruns: UInt64 = 0,
            audioOverflowFrames: UInt64 = 0,
            presentationLatency: Int64 = 0
        ) {
            self.framesRendered = framesRendered
            self.framesDropped = framesDropped
            self.framesHidden = framesHidden
            self.framesOverflowed = framesOverflowed
            self.framesPresented = framesPresented
            self.framesLate = framesLate
            self.audioUnderruns = audioUnderruns
            self.audioOverflowFrames = audioOverflowFrames
            self.presentationLatency = presentationLatency
        }
    }

    /// What paces the video (docs/architecture/engine.md#clock-and-av-sync).
    public struct Sync: Sendable, Equatable {
        /// The mode in effect: `displayResample` only while the display drives the clock, else `audio`, whatever
        /// `video.sync` is.
        public var mode: VideoSync
        /// Measured video speed over the played frame rate; 1 in `audio`.
        public var videoSpeed: Double
        /// Source audio frames per output frame the audio is resampled at; 1 in `audio`.
        public var audioSpeed: Double
        /// Refreshes per frame, such as 5 or 2.5; `nil` in `audio`.
        public var vsyncsPerFrame: Double?
        /// Times the refresh grid was rebuilt from the clock, across loads (docs/architecture/engine.md#clock-and-av-sync).
        public var slips: UInt64

        public init(mode: VideoSync = .audio, videoSpeed: Double = 1, audioSpeed: Double = 1, vsyncsPerFrame: Double? = nil, slips: UInt64 = 0) {
            self.mode = mode
            self.videoSpeed = videoSpeed
            self.audioSpeed = audioSpeed
            self.vsyncsPerFrame = vsyncsPerFrame
            self.slips = slips
        }
    }

    /// Format negotiation of the current video track: what the source is, what the decoder outputs, and what is drawn.
    // A class: a read copies one reference instead of every field, which keeps the binary small.
    public final class Video: Sendable {
        /// The track as the demuxer reports it: chroma format, bit depths, color as signaled, HDR metadata.
        public let source: VideoFormat
        /// The decoder's output layout, a `VideoPixelFormat` name such as `p010`.
        public let pixelFormat: String
        /// `false` if the decoder converts its native layout to `pixelFormat` (docs/architecture/engine.md#decoding).
        public let isNativeLayout: Bool
        /// `nil` until the Display Graph compiles.
        public let output: Output?

        public init(source: VideoFormat, pixelFormat: String, isNativeLayout: Bool, output: Output? = nil) {
            self.source = source
            self.pixelFormat = pixelFormat
            self.isNativeLayout = isNativeLayout
            self.output = output
        }
    }

    /// The drawable of the current Display Graph plan (docs/architecture/rendering.md#output-color).
    public struct Output: Sendable {
        public var size: PixelSize
        /// A `DisplayPixelFormat` name such as `rgb10a2Unorm`.
        public var pixelFormat: String
        public var color: OutputColor
        /// The source color the plan converts from, with unspecified fields resolved.
        public var sourceColor: ColorInfo
        /// What tone maps HDR: `system` (the compositor), `bt2390` (the graph's built-in curve), or a node id
        /// (`render.tonemap`); `nil` for SDR.
        public var toneMapper: String?

        public init(size: PixelSize, pixelFormat: String, color: OutputColor, sourceColor: ColorInfo, toneMapper: String? = nil) {
            self.size = size
            self.pixelFormat = pixelFormat
            self.color = color
            self.sourceColor = sourceColor
            self.toneMapper = toneMapper
        }
    }

    /// A Frame Graph segment of the current media: consecutive nodes of one runtime
    /// (docs/architecture/rendering.md#frame-graph).
    public struct FrameSegment: Sendable, Equatable {
        /// Its runtime's id.
        public var runtime: String
        /// `NodeDescriptor.id` of its nodes, in order.
        public var nodes: [String]
        /// Why the core bypassed it (it threw, ran past its time limit, or broke the time checks); `nil` while it runs.
        public var bypassReason: String?
        /// Frames it output; grows until `render.frame-nodes` changes.
        public var outputFrames: UInt64
        /// Nanoseconds the core measured in its `next()`, its input's excluded, its copies and conversions included.
        public var time: UInt64
        /// Its output's frame rate (`StreamSpec.frameRate`), which differs from its input's when it retimes; `nil` if
        /// unknown.
        public var frameRate: FrameRate?

        public init(
            runtime: String,
            nodes: [String],
            bypassReason: String? = nil,
            outputFrames: UInt64 = 0,
            time: UInt64 = 0,
            frameRate: FrameRate? = nil
        ) {
            self.runtime = runtime
            self.nodes = nodes
            self.bypassReason = bypassReason
            self.outputFrames = outputFrames
            self.time = time
            self.frameRate = frameRate
        }
    }

    /// Where a node of `NodeStatus` is.
    public enum NodePosition: Sendable, Equatable {
        /// In the Frame Graph, made from `render.frame-nodes` entry `entry`.
        case frame(entry: Int)
        /// In the Display Graph at `hook` (`Hook.description`, e.g. `main`), `nil` for an entry left out before it made
        /// nodes; `entry` is the index in `render.display-nodes` of the instance it was made for, `nil` for a node a
        /// module registers itself.
        case display(hook: String?, entry: Int?)
    }

    /// A node of the current media's graphs, and where it runs.
    public struct NodeStatus: Sendable, Equatable {
        /// `NodeDescriptor.id`; for an entry left out before it made nodes, its `type`.
        public var id: String
        public var position: NodePosition
        /// The `NodeType` id of the instance it was made for; `nil` for a node a module registers itself.
        public var type: String?
        /// Index in `frameSegments` of the segment it runs in, or was bypassed in; `nil` if left out otherwise or in
        /// the Display Graph.
        public var segment: Int?
        /// Index of the Display Graph plan's pass it runs in, of `planPassCount`; `nil` if left out or in the Frame
        /// Graph.
        public var pass: Int?
        /// Why it is left out (short English), `bypassedByUser` for an entry turned off, whatever else would leave it out; `nil` if it runs.
        public var skippedReason: String?
        /// Why the core bypassed the Display Graph node while it ran (short English): its entry's passes, or its own,
        /// took longer than a frame shows; `nil` otherwise. It runs again by itself after a while, or at once when its
        /// arguments or the values it reads change.
        public var bypassReason: String?
        /// Frames of the current Display Graph plan whose GPU time the runtime measured for its pass, a sample
        /// (docs/architecture/rendering.md#displayruntime); 0 if none.
        public var gpuFrames: UInt64
        /// Its pass's GPU time summed over `gpuFrames`, in nanoseconds.
        public var gpuTime: UInt64
        /// Its pass also runs built-in steps, whose time `gpuTime` includes: a sampler fetching in a fused pass.
        public var sharesPass: Bool
        /// It writes a texture other nodes bind (`NodeDescriptor.savedTexture`) rather than the picture: alone it changes
        /// nothing on screen.
        public var savesTexture: Bool

        /// `skippedReason` of an entry whose `bypass` is on.
        public static let bypassedByUser = "bypassed"

        public init(
            id: String,
            position: NodePosition,
            type: String? = nil,
            segment: Int? = nil,
            pass: Int? = nil,
            skippedReason: String? = nil,
            bypassReason: String? = nil,
            gpuFrames: UInt64 = 0,
            gpuTime: UInt64 = 0,
            sharesPass: Bool = false,
            savesTexture: Bool = false
        ) {
            self.id = id
            self.position = position
            self.type = type
            self.segment = segment
            self.pass = pass
            self.skippedReason = skippedReason
            self.bypassReason = bypassReason
            self.gpuFrames = gpuFrames
            self.gpuTime = gpuTime
            self.sharesPass = sharesPass
            self.savesTexture = savesTexture
        }
    }

    public var playback: Playback
    public var sync: Sync
    /// `nil` until a presenter is attached; restarts from 0 when the presenter is paired again.
    public var display: DisplayCounters?
    /// Passes in the current Display Graph plan; 0 without video.
    public var planPassCount: Int
    /// Passes a new overlay on the same frame redraws (`DisplayPlan.redrawPasses`); 0 when it redraws every pass.
    public var planRedrawPassCount: Int
    /// Implementations chosen for the current media; all `nil` when nothing is loaded.
    public var components: ActiveComponents
    /// `nil` without a decoded video track.
    public var video: Video?
    /// The Frame Graph's segments in order, those bypassed among them; empty without a Frame Graph.
    public var frameSegments: [FrameSegment]
    /// Frames the Frame Graph output ahead of the display, waiting in the frame queue; 0 without a Frame Graph.
    public var prereadFrames: Int
    /// The nodes of `render.frame-nodes` in its order, then those offered to the Display Graph in the order they run
    /// (by hook, a module's before the instances' of `render.display-nodes`), then the entries of `render.display-nodes`
    /// left out before they made nodes, and where they run or why not; empty without video.
    public var nodes: [NodeStatus]

    public init(
        playback: Playback = Playback(),
        sync: Sync = Sync(),
        display: DisplayCounters? = nil,
        planPassCount: Int = 0,
        planRedrawPassCount: Int = 0,
        components: ActiveComponents = ActiveComponents(),
        video: Video? = nil,
        frameSegments: [FrameSegment] = [],
        prereadFrames: Int = 0,
        nodes: [NodeStatus] = []
    ) {
        self.playback = playback
        self.sync = sync
        self.display = display
        self.planPassCount = planPassCount
        self.planRedrawPassCount = planRedrawPassCount
        self.components = components
        self.video = video
        self.frameSegments = frameSegments
        self.prereadFrames = prereadFrames
        self.nodes = nodes
    }
}
