import FlowDiagnostics
import FlowMedia
public import FlowModuleAPI
import os
import Synchronization

/// Long-lived `PresenterClient` for one presenter; forwards vsync to the current media's `RenderLoop`.
// @unchecked: `loop` is read and written only on the Render thread.
@_spi(Benchmark) public final class PresenterBridge: PresenterClient, @unchecked Sendable {
    var loop: RenderLoop?
    private let statistics: PlaybackStatistics
    private let latency: PresentationLatencyEstimator
    private let interval = Atomic<Int64>(16_666_667)
    private let onTargetChange: @Sendable () -> Void

    public init(
        statistics: PlaybackStatistics,
        latency: PresentationLatencyEstimator,
        onTargetChange: @escaping @Sendable () -> Void
    ) {
        self.statistics = statistics
        self.latency = latency
        self.onTargetChange = onTargetChange
    }

    public func vsync(_ timing: VSyncTiming) {
        interval.store(timing.interval, ordering: .relaxed)
        loop?.vsync(timing)
    }

    public func displayTargetDidChange() {
        onTargetChange()
    }

    public func frameDidPresent(_ frame: PresentedFrame) {
        FlowSignpost.event(FlowSignpost.present)
        statistics.framesPresented.wrappingAdd(1, ordering: .relaxed)
        // Against the estimate before this sample: frame selection already absorbs a steady latency (`DisplayTimebase`),
        // e.g. a GPU-heavy plan always one refresh behind, so only a frame later than the others moved on screen.
        let steady = latency.value
        let sample = latency.record(expected: frame.expectedTime, presented: frame.presentedTime)
        if sample - steady > interval.load(ordering: .relaxed) / 2 {
            statistics.framesLate.wrappingAdd(1, ordering: .relaxed)
        }
    }
}

/// Per-vsync work on the Render thread (docs/architecture/rendering.md#執行緒與元件): reads the display time from
/// `DisplayTimebase`, or from `DisplaySync` while display-resample is locked, takes the due frame from `FrameScheduler`,
/// or the next one for a frame step from `FrameStepper`, and the due overlays from `OverlayLayers`, renders if anything
/// changed, publishes `VideoProgress`, and stops vsync through `VSyncControl` once idle.
// @unchecked: state other than the atomics belongs to the Render thread.
@_spi(Benchmark) public final class RenderLoop: @unchecked Sendable {
    private let redraw = Atomic<Bool>(false)

    private let shared: PlaybackAtomics
    private var pipeline: (any DisplayPipeline)?
    /// The pipeline's plan follows `VSyncTiming.headroom` (`DisplayPlan.followsHeadroom`).
    private var followsHeadroom = false
    /// The headroom the current frame was drawn for.
    private var drawnHeadroom = 1.0
    private let timebase: DisplayTimebase
    private let frames: FrameScheduler
    private let progress: VideoProgress
    private let steps: FrameStepper
    private let vsyncs: VSyncControl
    // Unchecked: only the Render thread touches it, and a dynamic check would cost every vsync.
    @exclusivity(unchecked) private var overlays = OverlayLayers()
    private var wake: RunLoopWakeup?
    private let display: DisplaySync
    /// The display has a cadence, so `display` may lock; without one a vsync only tests this.
    private var paced = false

    /// - Parameter frameRate: The video's; sets the stall interval and a frame's nominal duration.
    public init(
        sync: SyncController,
        shared: PlaybackAtomics,
        queue: FrameQueue,
        presenter: any Presenter,
        latency: PresentationLatencyEstimator,
        frameRate: Double?
    ) {
        self.shared = shared
        let timing = FrameTiming(frameRate)
        timebase = DisplayTimebase(sync: sync, latency: latency)
        display = DisplaySync(sync: sync, shared: shared, latency: latency)
        frames = FrameScheduler(queue: queue, statistics: shared.statistics)
        progress = VideoProgress(shared: shared, frameInterval: timing.frameInterval)
        steps = FrameStepper(shared: shared, sync: sync)
        vsyncs = VSyncControl(presenter: presenter, hostClock: sync.clock.hostClock, stallInterval: timing.stallInterval)
    }

    /// What a frame rate sets: a frame's nominal duration and the stall interval, in nanoseconds.
    private struct FrameTiming {
        var frameInterval: Int64
        var stallInterval: Int64

        /// `frameRate`: per second; 30 if unknown.
        init(_ frameRate: Double?) {
            let fps = frameRate.flatMap { $0 > 0 ? $0 : nil } ?? 30
            frameInterval = Int64(1e9 / fps)
            // 2.5 frame durations: longer than a vsync interval at the content rate and short enough that the decoder,
            // `highWater` frames ahead, keeps up.
            stallInterval = max(Int64(2.5e9 / fps), 20_000_000)
        }
    }

    /// Nanoseconds without vsync after which `catchUp` consumes due frames instead.
    public var stallInterval: Int64 { vsyncs.stallInterval }

    /// When the stall fallback fires next; `nil` while disarmed.
    var fallbackDeadline: HostTime? { vsyncs.fallbackDeadline }

    // MARK: Render thread (via RenderThread.perform)

    /// `followsHeadroom`: the plan's `DisplayPlan.followsHeadroom`; the loop then draws again when the headroom changes.
    public func setPipeline(_ pipeline: any DisplayPipeline, followsHeadroom: Bool = false) {
        self.pipeline = pipeline
        self.followsHeadroom = followsHeadroom
        redraw.store(true, ordering: .relaxed)
    }

    /// Render thread. The video's frame rate changed (a Frame Graph's output, docs/architecture/rendering.md#frame-graph):
    /// the stall interval and a frame's nominal duration follow it.
    func setFrameRate(_ frameRate: Double?) {
        let timing = FrameTiming(frameRate)
        progress.setFrameInterval(timing.frameInterval)
        vsyncs.setStallInterval(timing.stallInterval, loop: self)
    }

    /// The cadence the display is paced at (`FramePacing.Plan.cadence`); `nil` without one.
    @_spi(Benchmark) public func setCadence(_ cadence: DisplayCadence?) {
        display.setCadence(cadence)
        paced = cadence != nil
    }

    /// Draws subtitle overlays from `queue` from the next vsync; `nil` stops drawing them.
    public func setOverlays(_ queue: OverlayQueue?) {
        if overlays.setSubtitles(queue) { requestRedraw() }
    }

    /// The source through which the Subtitle thread wakes this loop; made once, invalidated by `detach()`.
    func makeWake() -> RunLoopWakeup {
        if let wake { return wake }
        let made = RunLoopWakeup(loop: self)
        wake = made
        return made
    }

    /// From `RunLoopWakeup`: a due overlay arrived; restarts vsync if paused so the next vsync draws it.
    func overlaysDidChange() {
        guard !overlays.isEmpty else { return }
        activate()
    }

    /// Starts vsync if stopped, e.g. to show a seek result while paused.
    public func activate() {
        vsyncs.activate(self)
    }

    /// Before the loop is released: stops vsync, removes the fallback timer from the run loop, and releases the
    /// pipeline here, before the binding releases its `DisplayConnection` (docs/architecture/engine.md#核心協定).
    public func detach() {
        vsyncs.invalidate()
        pipeline = nil
        wake?.invalidate()
        wake = nil
        overlays.removeAll()
    }

    /// Render thread. Draws the current frame again on the next vsync (plan or target changed).
    func requestRedraw() {
        redraw.store(true, ordering: .relaxed)
        activate()
    }

    /// Render thread. Draws the current frame again on the next vsync with every pass: values the plan's nodes read
    /// changed, which an output the pipeline kept does not show.
    func redrawAllPasses() {
        pipeline?.invalidateKeptOutput()
        requestRedraw()
    }

    // MARK: Vsync

    public func vsync(_ timing: VSyncTiming) {
        vsyncs.deferFallback()
        let generation = shared.currentGeneration
        var (time, changed) = selectFrame(timing, generation: generation)
        // Only while the clock is stopped: playing, a vsync never reads the steps.
        var stepping = false
        if !time.isRunning { stepping = takeFrameStep(&time, generation: generation, catchingUp: false, changed: &changed) }
        if changed { progress.didSelect(frames, generation: generation) }
        // Overlays follow the display time, so they change on time even between frames.
        var overlayChanged = false
        if !overlays.isEmpty { overlayChanged = overlays.select(time: time.media) }

        let wantsRedraw = redraw.exchange(false, ordering: .relaxed) || (followsHeadroom && timing.headroom != drawnHeadroom)
        if changed || wantsRedraw || overlayChanged, let frame = frames.current, frame.generation == generation.rawValue, let pipeline {
            FlowSignpost.begin(FlowSignpost.render)
            // A literal nil without subtitles: copying an overlay out costs about as much as the rest of the call.
            let result = if overlays.isEmpty {
                pipeline.render(frame, overlay: nil, for: timing)
            } else {
                pipeline.render(frame, overlay: overlays.frame, for: timing)
            }
            FlowSignpost.end(FlowSignpost.render)
            if result == .deferred {
                // Otherwise a paused frame would never be drawn; vsync stays on until it is.
                redraw.store(true, ordering: .relaxed)
                // Not on screen yet: replaced before a later vsync draws it, it counts as dropped.
                if changed { frames.didDefer(generation: generation) }
            } else {
                // Only frames sent to the presenter: a rejected one never reaches the screen.
                if result == .committed { shared.statistics.framesRendered.wrappingAdd(1, ordering: .relaxed) }
                drawnHeadroom = timing.headroom
                frames.didDraw()
                progress.didDisplay(generation)
            }
        }

        let ended = progress.update(generation: generation, time: time, frames: frames)
        // Nothing left to draw: the generation is on screen, video has ended, or there is no pipeline to draw with
        // (a new one requests a redraw), and no frame step waits. While playing, only the end of video stops vsync.
        let idle = progress.isDisplayed(generation)
            || (ended && frames.queue.isEmpty)
            || (pipeline == nil && frames.current?.generation == generation.rawValue)
        if !redraw.load(ordering: .relaxed), !timebase.isPending, !stepping, idle, progress.isDrained(generation) || !shared.isPlaying {
            // Video drained (or paused): nothing more to pace.
            if paced { display.vsyncDidStop() }
            vsyncs.deactivate()
        }
    }

    /// The display time of `timing` and whether `frames` changed for it: from the lattice while display-resample is
    /// locked, else from the clock with hysteresis.
    @inline(__always)
    private func selectFrame(_ timing: VSyncTiming, generation: Generation) -> (DisplayTimebase.Time, Bool) {
        if paced { return selectPacedFrame(timing, generation: generation) }
        let time = timebase.time(at: timebase.displayTime(of: timing), generation: generation)
        return (time, frames.advance(generation: generation, time: time, margin: timing.interval / 4))
    }

    /// `selectFrame` with a cadence; out of line, so a vsync without one runs as before.
    @inline(never)
    private func selectPacedFrame(_ timing: VSyncTiming, generation: Generation) -> (DisplayTimebase.Time, Bool) {
        if let locked = display.update(timing, generation: generation, frames: frames) {
            let changed = frames.advance(generation: generation, upTo: locked.threshold)
            display.didSelect(changed: changed, frames: frames)
            return (DisplayTimebase.Time(media: locked.media, isRunning: true), changed)
        }
        let time = timebase.time(at: timebase.displayTime(of: timing), generation: generation)
        return (time, frames.advance(generation: generation, time: time, margin: timing.interval / 4))
    }

    /// The clock is stopped: takes the next queued frame for a forward frame step waiting (docs/architecture/engine.md#逐幀);
    /// `time` then holds at it, as the clock does, so overlays follow, and `changed` is set. Returns whether a step still
    /// waits, which keeps vsync and the fallback on.
    private func takeFrameStep(_ time: inout DisplayTimebase.Time, generation: Generation, catchingUp: Bool, changed: inout Bool) -> Bool {
        if let pts = steps.step(frames, generation: generation, catchingUp: catchingUp) {
            time.media = pts
            changed = true
        }
        return steps.isPending
    }

    // MARK: Stalled vsync

    /// Vsync stalled: consume due frames without drawing, so decoding, seeks, and EOF follow the clock rather than the
    /// display; they count in `framesHidden`, not `framesDropped`. Also drops frames of older generations, which would
    /// otherwise hold the decoder at `highWater`.
    /// The next vsync draws the current frame. Render thread, from the fallback timer.
    public func catchUp() {
        let now = vsyncs.hostClock.now()
        vsyncs.fallbackFired(at: now)
        let generation = shared.currentGeneration
        var time = timebase.time(at: now, generation: generation)
        var changed = frames.catchUp(generation: generation, time: time)
        var stepping = false
        if !time.isRunning { stepping = takeFrameStep(&time, generation: generation, catchingUp: true, changed: &changed) }
        if changed {
            progress.didSelect(frames, generation: generation)
            redraw.store(true, ordering: .relaxed)
        }
        _ = progress.update(generation: generation, time: time, frames: frames)
        // Nothing left to consume: paused with the generation's frame chosen and no frame step waiting, or video drained.
        // Vsync stays on to draw it.
        let chosen = frames.current?.generation == generation.rawValue
        if !timebase.isPending, (!shared.isPlaying && chosen && !stepping) || progress.isDrained(generation) {
            if paced { display.vsyncDidStop() }
            vsyncs.disarmFallback()
        }
    }
}
