import FlowDiagnostics
import FlowGraph
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import os
import Synchronization

/// What the display needs from a loaded media: its frames, the clock that times them, their format, and the subtitles
/// drawn over them.
struct VideoStream {
    let shared: PlaybackAtomics
    let sync: SyncController
    let queue: FrameQueue
    /// The video decoder's frames at load; a fallback decoder may change them (`DisplayBinding.setSource`).
    let source: StreamSpec
    /// Its overlays are composited from the first plan; told where they go whenever the plan changes.
    let subtitles: SubtitlePlayback
}

/// What the display's pacing follows besides the display (docs/architecture/engine.md#clock-and-av-sync).
struct PacingOptions: Equatable {
    var rate: Double
    var sync: VideoSync
}

@MainActor
extension PacingOptions {
    /// `playback.rate` and `video.sync` of `player`.
    init(_ player: any PlayerAPI) {
        self.init(rate: player.value(of: .playbackRate), sync: player.value(of: .videoSync))
    }
}

/// One media's video on the presenter: its `RenderLoop` on the Render thread and the `DisplayCompiler` of its plans
/// (docs/architecture/rendering.md#compilation). Made by `DisplayOutput.bind`; hands each new plan's pipeline to the loop, and
/// once the runtime took the plan, applies its output to the presenter and tells the subtitles its `OverlayTarget`. A
/// plan the runtime has not prepared is prepared off the main actor while the current pipeline keeps drawing.
///
/// Holds the connection on the main actor; `unbind()` releases the loop's pipeline on the Render thread first, so a
/// pipeline is never the connection's last reference (docs/architecture/engine.md#core-protocols). Counted in the route's
/// `ConnectionBindings` from `start` until `unbind`.
@MainActor
final class DisplayBinding {
    let presenterID: String
    let runtimeID: String
    /// Current Display Graph plan; `nil` until the target has a size.
    var plan: DisplayPlan? { compiler.plan }
    /// What tone maps the current plan's HDR (`DisplayGraph.Compiled.toneMapper`).
    var toneMapper: String? { compiler.toneMapper }
    /// The nodes offered, as when the media loaded or last `setNodes`.
    var nodes: [DisplayNodes.Node] { compiler.nodes }
    /// `PlayerStatistics.nodes` of the Display Graph: each offered node's pass in the current plan, or why it is left
    /// out (`DisplayGraph.Compiled.skipped`).
    var nodeStatuses: [PlayerStatistics.NodeStatus] { compiler.nodeStatuses }

    private let video: VideoStream
    private let compiler: DisplayCompiler
    private let presenter: any Presenter
    private let bindings: ConnectionBindings
    private let renderThread: RenderThread
    private let bridge: PresenterBridge
    private let loop: RenderLoop
    /// The pacing last given to the presenter and the loop.
    private var pacing: FramePacing.Plan?
    /// From the load or a seek until `playbackRestart`: the presenter has `FramePacing.Plan.restartRange`.
    private var isRestarting = true
    /// What the pacing follows (`setPacing`).
    private var pacingOptions: PacingOptions
    /// Lets the Subtitle thread wake the loop; set by `start`.
    private var wake: RunLoopWakeup?
    /// `PlaybackStatistics.framesRendered` when `judgeSlowNodes` last found new ones.
    private var framesDrawn: UInt64 = 0
    /// The runtime preparing a candidate plan off the main actor; one at a time.
    private var preparation: Task<Void, Never>?

    init(
        video: VideoStream,
        route: DisplayRoute,
        nodes: [DisplayNodes.Node],
        renderThread: RenderThread,
        latency: PresentationLatencyEstimator,
        pacing: PacingOptions
    ) {
        self.video = video
        pacingOptions = pacing
        compiler = DisplayCompiler(
            source: video.source,
            nodes: nodes,
            runtime: route.runtime,
            connection: route.connection
        )
        presenter = route.presenter
        presenterID = route.presenterID
        runtimeID = route.runtime.id.rawValue
        bindings = route.bindings
        self.renderThread = renderThread
        bridge = route.bridge
        loop = RenderLoop(
            sync: video.sync,
            shared: video.shared,
            queue: video.queue,
            presenter: route.presenter,
            latency: latency,
            frameRate: video.source.frameRate?.perSecond
        )
    }

    /// Compiles the first plan, with the subtitles' overlays if a track plays, and attaches the loop to the presenter's
    /// vsync. A runtime that rejects the overlay plan gets the plan without them. Awaits the runtime's preparation of the
    /// plan, if it needs one, before the first pipeline (docs/architecture/rendering.md#setup).
    /// - Throws: `CancellationError` if `isCurrent` is false after a preparation: a newer load or a stop took the
    ///   presenter meanwhile, so this binding applies nothing and never attaches its loop.
    func start(options: DisplayOptions, isCurrent: () -> Bool) async throws {
        compiler.options = options
        let queue = video.subtitles.overlays
        var overlays = queue != nil
        var made: DisplayCompiler.PlannedPipeline?
        compiling: while true {
            switch try compile(overlays: overlays) {
            case .unchanged:
                break compiling
            case .built(let pipeline):
                made = pipeline
                break compiling
            case .needsPreparation(let candidate):
                await Self.prepare(candidate, on: compiler.runtime)
                guard isCurrent() else { throw CancellationError() }
                compiler.didPrepare(candidate.plan)
                overlays = compiler.overlays
            }
        }
        let handoff = RenderHandoff((made?.pipeline, presenter, queue))
        let pacing = currentPacing()
        self.pacing = pacing
        let range = presentedRange(of: pacing)
        let followsHeadroom = made?.plan.followsHeadroom ?? false
        bindings.insert(ObjectIdentifier(self))
        let wake = await renderThread.run { [loop, bridge] in
            let (display, presenter, queue) = handoff.value
            bridge.loop = loop
            if let display { loop.setPipeline(display, followsHeadroom: followsHeadroom) }
            loop.setOverlays(queue)
            presenter.setFrameRateRange(range)
            loop.setCadence(pacing.cadence)
            loop.activate()
            return loop.makeWake()
        }
        self.wake = wake
        queue?.attach(wake)
    }

    /// Composites overlays from `queue` (`nil`: none) from the next vsync (docs/architecture/subtitles.md#overlay-queue);
    /// recompiles when overlays come or go, since only then does the plan have an `overlay` step.
    func setOverlays(_ queue: OverlayQueue?) {
        if let queue, let wake { queue.attach(wake) }
        let handoff = RenderHandoff(queue)
        renderThread.perform { [loop] in loop.setOverlays(handoff.value) }
        guard (queue != nil) != compiler.overlays else { return }
        rebuild(overlays: queue != nil)
    }

    /// Display target or `options` changed: recompiles, and updates the pacing if it changed. A failure keeps the current
    /// pipeline. Values nodes read that changed build a new pipeline even for an unchanged plan, which draws the paused
    /// frame again.
    func recompile(options: DisplayOptions) {
        compiler.options = options
        updatePacing()
        rebuild(overlays: compiler.overlays)
        // The current headroom may have changed while vsync is stopped (paused).
        if plan?.followsHeadroom == true { activate() }
    }

    /// Modules registered or removed nodes, or the instances of `render.display-nodes` changed: compiles with `nodes`
    /// and `options`, which hold the properties they read, building a pipeline even for an unchanged plan if the nodes
    /// or their arguments differ. Returns whether the nodes did, by identity.
    func setNodes(_ nodes: [DisplayNodes.Node], options: DisplayOptions) -> Bool {
        let change = compiler.setNodes(nodes)
        guard change != .none else { return false }
        recompile(options: options)
        return change == .nodes
    }

    /// The video decoder changed (docs/architecture/engine.md#decoding): compiles for its frames, unless only their
    /// `frameRate` or `timeGrid` changed, which only the pacing and the loop's timing follow. Frames of the old format
    /// left in the queue are not drawn by the new pipeline.
    func setSource(_ source: StreamSpec) {
        let (frameRate, pacingRate) = (compiler.source.frameRate, compiler.source.pacingRate)
        let changesPlans = compiler.setSource(source)
        if source.pacingRate != pacingRate { updatePacing() }
        if source.frameRate != frameRate {
            let perSecond = source.frameRate?.perSecond
            renderThread.perform { [loop] in loop.setFrameRate(perSecond) }
        }
        if changesPlans { rebuild(overlays: compiler.overlays) }
    }

    /// A seek began (`true`) or playback restarted (`false`): the presenter gets `FramePacing.Plan.restartRange` until
    /// the restart, then the pacing's range.
    func setRestarting(_ restarting: Bool) {
        guard restarting != isRestarting else { return }
        isRestarting = restarting
        guard let pacing, pacing.restartRange != pacing.range else { return }
        let range = presentedRange(of: pacing)
        let handoff = RenderHandoff(presenter)
        renderThread.perform { handoff.value.setFrameRateRange(range) }
    }

    /// `playback.rate` or `video.sync` changed: updates the pacing if it changed.
    func setPacing(_ options: PacingOptions) {
        pacingOptions = options
        updatePacing()
    }

    /// While playing, each poll of the playback monitor, `seconds` after the one before: bypasses the nodes whose pass ran
    /// longer than a frame shows, the refresh interval or the frame's duration at the playback rate, whichever is longer,
    /// or runs one bypassed earlier again, and rebuilds (docs/architecture/rendering.md#compilation). Not at an unknown frame
    /// rate, whose frames may show far longer than a refresh, nor while none is drawn: the window is hidden or playback
    /// waits for data.
    func judgeSlowNodes(after seconds: Double) {
        guard !compiler.nodes.isEmpty, let range = pacing?.range, let fps = compiler.source.frameRate?.perSecond else { return }
        let rate = video.shared.rate
        guard rate > 0, range.preferred > 0, fps > 0 else { return }
        let limit = max(1e9 / range.preferred, 1e9 / fps / rate)
        let drawn = video.shared.statistics.framesRendered.load(ordering: .relaxed)
        guard drawn != framesDrawn else { return }
        framesDrawn = drawn
        guard compiler.bypassSlowNodes(limit: UInt64(limit)) || compiler.retrySlowNodes(after: seconds) else { return }
        rebuild(overlays: compiler.overlays)
    }

    /// Hands a new pipeline to the loop if the plan changed, or has the runtime prepare it first; a failure keeps the
    /// current one and its overlays, so later changes do not compile the rejected plan again.
    private func rebuild(overlays: Bool) {
        do {
            switch try compile(overlays: overlays) {
            case .unchanged:
                return
            case .built(let made):
                let handoff = RenderHandoff(made.pipeline)
                let followsHeadroom = made.plan.followsHeadroom
                renderThread.perform { [loop] in
                    loop.setPipeline(handoff.value, followsHeadroom: followsHeadroom)
                    loop.requestRedraw()
                }
            case .needsPreparation(let candidate):
                prepare(candidate)
            }
        } catch {
            FlowLog.graph.failure(.error, "display pipeline failed", error)
        }
    }

    /// Compiles on the main actor and applies a new plan's output; never prepares, so the interval shows what Main
    /// spends.
    private func compile(overlays: Bool) throws -> DisplayCompiler.Compilation {
        let interval = FlowSignpost.beginControl(FlowSignpost.make, "display pipeline")
        defer { FlowSignpost.endControl(FlowSignpost.make, interval) }
        let compilation = try compiler.compile(for: presenter.target, overlays: overlays)
        if case .built(let made) = compilation { apply(made.plan) }
        return compilation
    }

    /// Has the runtime prepare `candidate`, then rebuilds from the state current then: plans superseded meanwhile are
    /// neither prepared nor applied, and the current pipeline keeps drawing until then. One at a time; a candidate
    /// needed meanwhile is found by that rebuild.
    private func prepare(_ candidate: DisplayGraph.Compiled) {
        guard preparation == nil else { return }
        let runtime = compiler.runtime
        preparation = Task { @concurrent [weak self] in
            await Self.prepare(candidate, on: runtime)
            await self?.didPrepare(candidate)
        }
    }

    /// `preparation` finished: rebuilds, unless `unbind` cancelled it.
    private func didPrepare(_ candidate: DisplayGraph.Compiled) {
        guard !Task.isCancelled else { return }
        preparation = nil
        compiler.didPrepare(candidate.plan)
        rebuild(overlays: compiler.overlays)
    }

    /// Off the main actor, so compiling pipeline states never blocks it.
    @concurrent
    private nonisolated static func prepare(_ candidate: DisplayGraph.Compiled, on runtime: any DisplayRuntime) async {
        let interval = FlowSignpost.beginControl(FlowSignpost.make, "prepare display pipeline")
        await runtime.preparePipeline(for: candidate.plan, nodes: candidate.nodes)
        FlowSignpost.endControl(FlowSignpost.make, interval)
    }

    /// Only once the pipeline exists: a plan the runtime rejects must not change the presenter.
    private func apply(_ plan: DisplayPlan) {
        presenter.apply(plan.output)
        video.subtitles.setTarget(OverlayTarget(size: plan.output.size, video: plan.geometry.destination))
    }

    /// Starts vsync if stopped, e.g. to show a seek result while paused.
    func activate() {
        renderThread.perform { [loop] in loop.activate() }
    }

    /// Returns once the Render thread finished the vsync or `catchUp` in progress, so a forward frame step it was taking
    /// is done and its `shownFrame` published.
    func settleFrameSteps() async {
        await renderThread.run {}
    }

    /// Stops vsync, releases the loop's pipeline, and detaches the loop; call before the media is released. The last
    /// binding of the connection to unbind releases what drawing held.
    func unbind() async {
        // Its rebuild is not run; the runtime finishes compiling, which only fills its cache.
        preparation?.cancel()
        preparation = nil
        await renderThread.run { [loop, bridge] in
            loop.detach()
            if bridge.loop === loop { bridge.loop = nil }
        }
        bindings.remove(ObjectIdentifier(self))
    }

    private func presentedRange(of pacing: FramePacing.Plan) -> FrameRateRange {
        isRestarting ? pacing.restartRange : pacing.range
    }

    private func currentPacing() -> FramePacing.Plan {
        FramePacing.plan(
            frameRate: compiler.source.pacingRate, rate: pacingOptions.rate, refreshRates: presenter.target.refreshRateRange,
            sync: pacingOptions.sync
        )
    }

    /// Refresh rates are not in the plan, so only the pacing follows them (docs/architecture/engine.md#presenter); the
    /// presenter gets the range and the loop the cadence only when changed. Before `start`, which applies the pacing
    /// current then, nothing.
    private func updatePacing() {
        let new = currentPacing()
        guard let old = pacing, new != old else { return }
        pacing = new
        let range = presentedRange(of: new) != presentedRange(of: old) ? presentedRange(of: new) : nil
        let cadence = new.cadence
        let cadenceChanged = cadence != old.cadence
        let handoff = RenderHandoff(presenter)
        renderThread.perform { [loop] in
            if let range { handoff.value.setFrameRateRange(range) }
            if cadenceChanged { loop.setCadence(cadence) }
        }
    }
}
