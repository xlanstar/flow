public import FlowDiagnostics
public import FlowMedia

/// Identifies a `NodeRuntime`, e.g. `"metal4"`.
public struct RuntimeID: RawRepresentable, Sendable, Hashable, CustomStringConvertible {
    public var rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }
}

/// Executes graph nodes; identity only, `id` unique among registered runtimes. Capabilities come from refined protocols
/// such as `DisplayRuntime`.
public protocol NodeRuntime: AnyObject, Sendable {
    var id: RuntimeID { get }
}

/// Whether a runtime takes something offered to it.
public enum Acceptance: Sendable, Equatable {
    case accepted
    /// `reason`: a short English phrase for logs and `PlayerError.detail`, e.g. `"not a Metal presenter"`.
    case rejected(reason: String)
}

/// Runs the Display Graph and provides its built-in steps. The core pairs each presenter with a runtime that accepts it
/// (docs/architecture/rendering.md#runtime-介面).
public protocol DisplayRuntime: NodeRuntime {
    /// Frame layouts this runtime samples directly (zero-copy); the core passes them to video decoders as `accepting`
    /// (docs/architecture/engine.md#解碼策略).
    var acceptedPixelFormats: Set<VideoPixelFormat> { get }
    /// Built-in steps it runs; `FlowGraph` compiles plans of only these: without a required one (`chromaUpsample`,
    /// `yuvToRGB`, `scale`) it rejects the plan, without an optional one it leaves the step out or takes another path
    /// (docs/architecture/rendering.md#runtime-介面).
    var supportedSteps: Set<DisplayStep.Kind> { get }
    /// Most frames a pipeline keeps after `render` returns (GPU work in flight); the core counts them toward the frames
    /// it holds (docs/architecture/engine.md#幀數預算).
    var maxFramesInFlight: Int { get }
    /// Control plane. Whether this runtime can draw into `presenter`, and why not.
    func accepts(_ presenter: any Presenter) -> Acceptance
    /// Control plane, once per pairing with a presenter this runtime accepts. The result owns what drawing into
    /// `presenter` needs (e.g. command queue, texture cache).
    func connect(_ presenter: any Presenter) throws -> any DisplayConnection
    /// Control plane; must not block. Whether `DisplayConnection.makePipeline(plan, nodes:)` would return without
    /// building expensive state (pipeline states); the core prepares the plan first when it would not
    /// (docs/architecture/rendering.md#編譯).
    func isPipelinePrepared(for plan: DisplayPlan, nodes: [any ShaderNode]) -> Bool
    /// Off the main actor and the Render thread, possibly alongside `makePipeline` for other plans. Builds and keeps
    /// what `makePipeline(plan, nodes:)` would build, so that call does not; leaves failures to `makePipeline`, which
    /// throws them.
    func preparePipeline(for plan: DisplayPlan, nodes: [any ShaderNode]) async
}

extension DisplayRuntime {
    /// Nothing to prepare.
    public func isPipelinePrepared(for plan: DisplayPlan, nodes: [any ShaderNode]) -> Bool { true }
    public func preparePipeline(for plan: DisplayPlan, nodes: [any ShaderNode]) async {}
}

/// A `DisplayRuntime` paired with one presenter; owns the per-presenter resources.
///
/// The core releases it on the control plane, after every pipeline made from it, so its `deinit` may wait for the GPU
/// while a pipeline's must not (docs/architecture/engine.md#核心協定).
public protocol DisplayConnection: AnyObject {
    /// Control plane. Builds a pipeline for `plan`, whose `NodePass`es and sampler fetches run `nodes` (this runtime's
    /// `ShaderNode`s, by `DisplayStep.Node.index`); the core then applies `plan.output` to the presenter
    /// (`Presenter.apply`). Called again whenever the plan changes, so cache expensive state (pipeline states) in the
    /// runtime; for a plan `DisplayRuntime.isPipelinePrepared` reports prepared, build none. `plan` meets the plan
    /// invariants (docs/architecture/rendering.md#plan-不變式), so throw only for what this runtime cannot run.
    func makePipeline(_ plan: DisplayPlan, nodes: [any ShaderNode]) throws -> any DisplayPipeline
    /// Control plane, after the core released every pipeline made from this connection (the last media drawing into
    /// the presenter unloaded); none is made during the call. Releases what drawing held, such as the frames, the
    /// textures of decoded surfaces, and memory kept for later pipelines, so it goes back; may wait briefly for frames in
    /// flight.
    func releaseIdleResources()
    /// Any thread. Counters of every pipeline made from this connection, read on demand
    /// (docs/architecture/rendering.md#runtime-介面); record them lock-free, without allocating, on the Render thread
    /// and GPU completion threads. Reads show that someone watches: a runtime may measure GPU time only for a sample of
    /// frames otherwise.
    var statistics: DisplayCounters { get }
    /// Any thread; unlike `statistics`, reading makes the runtime measure no more frames. The GPU time of each pass of
    /// the pipeline this connection made last, in plan order, if it was made for `plan`; empty otherwise, or if the
    /// runtime times no pass of it (docs/architecture/rendering.md#displayruntime).
    func passTimes(for plan: DisplayPlan) -> [DisplayPassTime]
}

extension DisplayConnection {
    /// Times no pass.
    public func passTimes(for plan: DisplayPlan) -> [DisplayPassTime] { [] }
}

/// GPU time of one pass of a display pipeline over the frames the runtime timed per pass
/// (`DisplayConnection.passTimes(for:)`).
public struct DisplayPassTime: Sendable, Equatable {
    /// Timed frames `recentMinimum` covers: the latest ones.
    public static let recentFrames = 8

    /// Frames timed.
    public var frames: UInt64
    /// Sum over `frames`, in nanoseconds.
    public var time: UInt64
    /// The least time of the latest `recentFrames` timed frames, in nanoseconds; 0 until that many: above a limit, the
    /// pass ran past it in each.
    public var recentMinimum: UInt64

    public init(frames: UInt64 = 0, time: UInt64 = 0, recentMinimum: UInt64 = 0) {
        self.frames = frames
        self.time = time
        self.recentMinimum = recentMinimum
    }
}

/// A compiled Display Graph. `render` runs on the Render thread.
public protocol DisplayPipeline: AnyObject {
    /// Render thread, at most once per vsync, inside `PresenterClient.vsync`; must not block.
    /// Draws `frame` per the plan into the presenter's current drawable, to be shown at `vsync.presentationTime` on a
    /// display at `vsync.headroom`, with `overlay` (subtitles) on top when the plan composites overlays. The core calls
    /// it only when the frame, the overlay, the plan, or for a plan that follows it (`DisplayPlan.followsHeadroom`) the
    /// headroom changed; otherwise the previous image stays on screen. Draws only into a drawable of the plan's
    /// `DisplayPlan.Output` (docs/architecture/rendering.md#視窗大小影響縮放的路線).
    @discardableResult
    func render(_ frame: VideoFrame, overlay: OverlayFrame?, for vsync: VSyncTiming) -> RenderResult

    /// Render thread, outside `render`. Values the plan's nodes read changed while the plan did not (`configure` ran with
    /// new ones): the next `render` runs every pass, even for the frame drawn last, rather than only a new overlay over
    /// an output it kept (`DisplayPlan.redrawPasses`).
    func invalidateKeptOutput()
}

extension DisplayPipeline {
    /// For a pipeline that keeps no output between calls.
    public func invalidateKeptOutput() {}
}

/// What `DisplayPipeline.render` did with a frame.
public enum RenderResult: Sendable {
    /// Committed to the presenter's drawable.
    case committed
    /// Not drawn yet: no drawable, the GPU is busy, or the drawable is not yet of the plan's output. The core draws
    /// again at the next vsync.
    case deferred
    /// This pipeline can never draw the frame (e.g. another pixel format); the core does not try again.
    case rejected
}

/// Draws single frames into new images, apart from any presenter (seek bar thumbnails, docs/architecture/engine.md#縮圖).
public protocol ImageRuntime: NodeRuntime {
    /// Frame layouts its renderers sample directly; the core passes them to the thumbnail decoder as `accepting`.
    var acceptedPixelFormats: Set<VideoPixelFormat> { get }
    /// Any thread but Render; may block. The renderer owns its GPU queue and resources, shared with no presenter.
    func makeImageRenderer() throws -> any ImageRenderer
}

/// Runs `DisplayPlan`s whose output is a new image rather than a drawable.
public protocol ImageRenderer: AnyObject {
    /// One call at a time, off the data plane; blocks until the GPU finishes. Draws `frame` per `plan` into a new image
    /// of `plan.output`'s size, format, and color. `plan` meets the plan invariants
    /// (docs/architecture/rendering.md#plan-不變式), so throw only for what this runtime cannot run.
    func render(_ frame: VideoFrame, plan: DisplayPlan) throws -> RenderedImage
}

/// An image an `ImageRenderer` drew.
// @unchecked Sendable: `contents` is an immutable IOSurface, which is thread-safe.
public struct RenderedImage: @unchecked Sendable {
    /// For `CALayer.contents`: an IOSurface tagged with the plan's output color space.
    public let contents: AnyObject
    public let size: PixelSize
    /// Memory the image holds.
    public let byteCount: Int

    public init(contents: AnyObject, size: PixelSize, byteCount: Int) {
        self.contents = contents
        self.size = size
        self.byteCount = byteCount
    }
}

/// Runs Frame Graph segments.
public protocol FrameRuntime: NodeRuntime {
    /// Any thread but the main actor, possibly several at once, as `NodeType.make`. What a segment of `nodes` needs from
    /// its input.
    func requirements(for nodes: [any RenderNode]) -> SegmentRequirements
    /// Background; may block. Compiles consecutive nodes of this runtime into one segment that pulls frames from `input`
    /// and holds at most `maxHeldFrames` of its outputs at once. A call past the first frame's time limit is abandoned
    /// (docs/architecture/rendering.md#frame-graph): its segment is released unused once it returns, and the chain is
    /// built again meanwhile, so calls may run at once, for the same `input` too.
    func makeSegment(_ nodes: [any RenderNode], input: any FrameSource, maxHeldFrames: Int) throws -> any FrameSource
}

/// What a Frame Graph segment needs from its input.
public struct SegmentRequirements: Sendable, Equatable {
    /// Input layouts it accepts, preferred first, including those the runtime converts itself.
    public var pixelFormats: [VideoPixelFormat]
    /// Input frames the segment holds (time window, threads), like a decoder's `outputDelay`.
    public var heldInputFrames: Int

    public init(pixelFormats: [VideoPixelFormat], heldInputFrames: Int) {
        self.pixelFormats = pixelFormats
        self.heldInputFrames = heldInputFrames
    }
}
