public import FlowComponents
public import FlowController
import FlowDiagnostics
import FlowGraph
public import FlowMedia
public import FlowModuleAPI
public import FlowPlayerAPI
import Foundation
import os

/// The playback engine's control plane (docs/architecture/engine.md): maps Commands and Properties onto the state
/// machine, serializes loads, and handles failures. The loaded media is a `MediaPipeline`; video reaches the presenter
/// through `DisplayOutput`.
///
/// Drive playback only through `player` (Commands and Properties). Call `shutdown()` before releasing; the session is
/// unusable afterwards (its commands are unregistered).
///
/// ```swift
/// let session = PlayerSession(store: store, player: player)
/// try await session.attach(PresentationSurface(metalLayer))
/// try await player.execute(.load, LoadRequest(url))
/// ```
@MainActor
public final class PlayerSession {
    let player: any PlayerBackend
    let store: ComponentStore
    let configuration: EngineConfiguration
    public let hostClock: any HostClock
    /// Counters across loads.
    let statistics: PlaybackStatistics

    public var state: PlaybackState { machine.state }
    /// Implementations chosen for the current media.
    public var activeComponents: ActiveComponents {
        var components = pipeline?.components ?? ActiveComponents()
        components.presenter = binding?.presenterID
        components.displayRuntime = binding?.runtimeID
        return components
    }

    /// Current Display Graph plan (docs/benchmark.md#pass-count).
    public var displayPlan: DisplayPlan? { binding?.plan }
    /// Current media time; `.zero` when nothing is loaded.
    public var position: MediaTime { pipeline?.position ?? .zero }

    /// Kernel ids of the engine's threads (data plane and Render), for CPU sampling in tests.
    @_spi(Testing) public var engineThreadIDs: [UInt64] {
        (pipeline?.threadIDs ?? []) + [display.threadID].compactMap(\.self)
    }

    /// Thumbnail requests in progress and waiting, for tests.
    @_spi(Testing) public var thumbnailRequests: (running: Bool, waiting: Bool) { thumbnails.requests }

    private var machine = PlaybackStateMachine()
    private(set) var isShutDown = false
    let display: DisplayOutput
    private let thumbnails: ThumbnailService
    private(set) var pipeline: MediaPipeline?
    /// The current media's video on the presenter; set and cleared with `pipeline`.
    var binding: DisplayBinding? {
        didSet { observeNodeProperties() }
    }
    /// The properties `binding`'s nodes read.
    var nodePropertyObservers: [ObserverToken] = []
    /// The nodes of `render.display-nodes`.
    let displayNodeInstances = DisplayNodeInstances()
    /// The phase of `load`, and which load built `pipeline`.
    let loads = LoadCoordinator()
    /// Clamped target of the seek in progress; the base of relative seeks until `playbackRestart`.
    private(set) var seekTarget: MediaTime?
    /// When the pending load or seek restarts playback, and when playback ends.
    private let monitor: PlaybackMonitor
    /// Decoder failures and resets, and audio output format changes.
    let eventPolicy: PipelineEventPolicy
    var observers: [ObserverToken] = []
    /// The pipeline whose reselection is queued and has not started (`componentsChanged`).
    weak var pendingReselection: MediaPipeline?
    /// Cancels the media `reopen` opens, if the media is unloaded meanwhile.
    var reopenCancellation: MediaCancellation?
    /// The pipeline whose Frame Graph change is queued and has not started (`frameNodesChanged`).
    weak var pendingFrameGraph: MediaPipeline?

    public init(
        store: ComponentStore,
        player: any PlayerBackend,
        configuration: EngineConfiguration = EngineConfiguration(),
        hostClock: any HostClock = SystemHostClock()
    ) {
        // Fail here rather than in a queue `init` on the next load.
        precondition(configuration.violations.isEmpty, "Invalid EngineConfiguration: \(configuration.violations.joined(separator: "; "))")
        self.store = store
        self.player = player
        self.configuration = configuration
        self.hostClock = hostClock
        let latency = PresentationLatencyEstimator()
        let statistics = PlaybackStatistics(presentationLatency: latency)
        self.statistics = statistics
        display = DisplayOutput(statistics: statistics, latency: latency)
        let thumbnails = ThumbnailService(store: store, player: player, configuration: configuration, hostClock: hostClock)
        self.thumbnails = thumbnails
        monitor = PlaybackMonitor(configuration: configuration, hostClock: hostClock)
        eventPolicy = PipelineEventPolicy(store: store)
        display.onTargetChange = { [weak self] in self?.recompileDisplay() }
        player.provideThumbnails { [weak thumbnails] in try await thumbnails?.thumbnail(at: $0, maxSize: $1) }
        monitor.subject = { [weak self] in self?.monitorSubject }
        eventPolicy.restartDecoding = { [weak self] in self?.restartDecoding($0) }
        eventPolicy.setSource = { [weak self] in self?.setSource(of: $0) }
        eventPolicy.turnSubtitlesOff = { [weak self] in self?.player.publish(.subTrack, nil) }
        registerCommands()
        observeProperties()
        // Modules register and revoke components while the session lives.
        observers.append(store.observe { [weak self] in
            self?.publishSchemes()
            self?.publishNodeChoices()
            self?.publishNodeTypes()
            self?.nodeTypesChanged()
            self?.componentsChanged()
        })
        publishSchemes()
        publishNodeChoices()
        publishNodeTypes()
        observeDisplayNodeInstances()
        observeMonitor()
        // Pulled, not published: reading costs nothing until a frontend asks (docs/architecture/player-api.md#statistics).
        player.provideStatistics { [weak self] in self?.currentStatistics ?? PlayerStatistics() }
    }

    private var currentStatistics: PlayerStatistics {
        var current = PlayerStatistics(
            playback: statistics.snapshot(),
            sync: statistics.sync(pipeline?.displaySyncStatistics),
            display: display.displayStatistics,
            planPassCount: displayPlan?.passes.count ?? 0,
            planRedrawPassCount: displayPlan?.redrawPasses.count ?? 0,
            components: activeComponents,
            video: pipeline?.video?.statistics(output: displayPlan.map { PlayerStatistics.Output($0, toneMapper: binding?.toneMapper) })
        )
        pipeline?.video?.frameGraphStatistics(into: &current)
        // Entries that made no nodes with or without a video, so editors show why, e.g. a shader that does not compile.
        current.nodes += (current.video == nil ? [] : binding?.nodeStatuses ?? []) + displayNodeInstances.statuses
        return current
    }

    // MARK: Public API

    /// Creates the presenter for `surface` and pairs it with a display runtime (first `PresenterFactory` that accepts
    /// `surface` and whose presenter a runtime accepts). Takes effect on the next load; a load started while this runs
    /// waits for it.
    public func attach(_ surface: PresentationSurface) async throws(PlayerError) {
        guard !isShutDown else { throw PlayerError(.shutDown) }
        loads.attachBegan()
        defer { loads.attachEnded() }
        do {
            try await display.attach(surface, factories: store.presenterFactories, runtimes: store.displayRuntimes)
        } catch {
            throw PlayerError(error, fallback: .displayFailed)
        }
    }

    /// Stops playback and every engine thread. Afterwards commands throw `CommandError.unknownCommand`.
    public func shutdown() async {
        guard !isShutDown else { return }
        isShutDown = true
        unregisterCommands()
        await stop()
        await display.shutdown()
        observers.removeAll()
    }

    // MARK: Load / seek / stop (the `load`, `seek`, `stop` commands)

    /// Opens `request.url`, replacing the current media (docs/architecture/player-api.md#commands-and-properties).
    func load(_ request: LoadRequest) async throws {
        try await load(request, reopening: nil)
    }

    /// `reopening`: the loaded media's source and demuxer opened again (`reopen`); the load keeps the media's properties
    /// and `sub.track` rather than resetting them.
    func load(_ request: LoadRequest, reopening: sending OpenedMedia?) async throws {
        let ticket = loads.begin()
        // Changes after this may be missing from the snapshots the load takes.
        let revision = store.revision
        let subtitleTrack: SubtitleTrackChoice = reopening == nil ? .defaultTrack : .number(player.value(of: .subTrack))
        let opened = try await replaceMedia(with: request, ticket: ticket, reopening: reopening)
        loads.build(ticket)
        monitor.beginInterval(FlowSignpost.load)

        let route: DisplayRoute?
        let built: MediaPipeline
        do {
            // Before building, so the video decoder is made for the runtime that draws it.
            route = try display.prepare(factories: store.presenterFactories, runtimes: store.displayRuntimes)
            built = try await MediaPipelineBuilder.build(
                self.request(for: request, subtitleTrack: subtitleTrack, route: route, ticket: ticket),
                opened: opened,
                cancellation: ticket.cancellation
            )
        } catch {
            // Superseded: the error may be the cancelled source's.
            guard loads.isCurrent(ticket) else { throw CancellationError() }
            loads.fail(ticket)
            fail(error)
            throw error
        }
        guard loads.isCurrent(ticket) else {
            await built.shutdown()
            throw CancellationError()
        }

        let binding: DisplayBinding?
        do {
            binding = try await bindDisplay(built, route: route, ticket: ticket)
        } catch {
            await built.shutdown()
            guard loads.isCurrent(ticket) else { throw CancellationError() }
            let failure = PlayerError(error, fallback: .displayFailed)
            loads.fail(ticket)
            fail(failure)
            throw failure
        }
        guard loads.isCurrent(ticket) else {
            await binding?.unbind()
            await built.shutdown()
            throw CancellationError()
        }
        let pending = loads.finish(ticket)
        hold(built, binding: binding, request: request)
        for event in pending { handle(event, from: ticket) }
        // The instances of `render.display-nodes` may have been made since the binding took them.
        updateDisplayNodes()
        if store.revision != revision {
            componentsChanged()
        } else if player.value(of: .renderFrameNodes) != built.video?.frameGraphSetup.entries {
            frameNodesChanged()
        }
    }

    /// The `loaded` phase: the session holds the media, publishes its properties, and plays unless paused.
    private func hold(_ built: MediaPipeline, binding: DisplayBinding?, request: LoadRequest) {
        let url = request.url
        pipeline = built
        self.binding = binding
        thumbnails.setMedia(url, format: built.videoFormat)
        // Target changes during `bindDisplay` (e.g. the first layout) found no binding yet.
        recompileDisplay()
        applyRate()
        applyAudioGain()

        publishMediaProperties(built)
        // The clock holds at the clamped `request.start`, the base of relative seeks until `playbackRestart`.
        if request.start != nil { seekTarget = built.position }
        player.publish(.playbackPosition, built.position)
        publishDisplaySize()
        transition(.loaded)
        monitor.beginRestart()
        let components = String(describing: activeComponents)
        FlowLog.engine.publish(.default, "loaded \(url.lastPathComponent): \(components)")
        player.emit(.fileLoaded(url))
        if !player.value(of: .playbackPaused) { play() }
    }

    /// The `opening` phase: waits for an attach in progress, then unloads the current media for `request` and enters
    /// `loading`. With media loaded, first opens the source and demuxer, unless `reopening` has, and throws, keeping the
    /// media, if they fail; returns them for `MediaPipelineBuilder.build`.
    private func replaceMedia(
        with request: LoadRequest,
        ticket: LoadCoordinator.Ticket,
        reopening: sending OpenedMedia?
    ) async throws -> sending OpenedMedia? {
        let reopens = reopening != nil
        if let reopening {
            ticket.cancellation.add(reopening.source)
            ticket.cancellation.add(reopening.demuxer)
        }
        var opened = reopening
        // Without a presenter the media would load without video.
        await loads.waitForAttach()
        try checkLoad(ticket)
        if pipeline != nil, opened == nil {
            // Only a replacing load returns to the main actor between opening and building; a first load does both in
            // one task (PERF-02).
            do {
                opened = try await MediaPipelineBuilder.open(
                    request.url,
                    mediaSources: store.mediaSourceFactories,
                    demuxers: store.demuxerFactories,
                    cancellation: ticket.cancellation
                )
            } catch {
                // Superseded: the error may be the cancelled source's.
                try checkLoad(ticket)
                throw error
            }
            try checkLoad(ticket)
        }
        await unload()
        // Shut down while unloading: a pipeline made now would outlive the session's threads.
        try checkLoad(ticket)
        player.publish(.playbackPaused, request.paused)
        if !reopens { resetMediaProperties(path: request.url.playbackPath) }
        transition(.load)
        return opened
    }

    /// Throws `shutDown` after `shutdown()`, or `CancellationError` if a newer load or a stop superseded the load.
    private func checkLoad(_ ticket: LoadCoordinator.Ticket) throws {
        guard !isShutDown else { throw EngineError.shutDown }
        guard loads.isCurrent(ticket) else { throw CancellationError() }
    }

    /// The `seek` command: a relative target adds to the seek in progress, so repeated arrow keys add up (mpv).
    func seek(_ request: SeekRequest) throws {
        switch request.target {
        case .absolute(let target):
            try seek(to: target, mode: request.mode)
        case .relative(let offset):
            guard let pipeline else { throw EngineError.notLoaded }
            try seek(to: (seekTarget ?? pipeline.position) + offset, mode: request.mode)
        }
    }

    /// Seeks the current media (docs/architecture/engine.md#state-machine-and-seeking).
    /// Old frames and samples are dropped by generation, without waiting.
    private func seek(to target: MediaTime, mode: SeekMode = .exact) throws {
        guard let pipeline = seekablePipeline else { throw EngineError.notLoaded }
        guard pipeline.isSeekable else { throw EngineError.notSeekable }
        let paused = pauseBeforeSeek(pipeline)
        let clamped = pipeline.seek(to: target, mode: mode)
        didSeek(pipeline, to: clamped, paused: paused)
    }

    /// `frame-step` (docs/architecture/engine.md#frame-stepping): pauses, then shows the frame after or before the one on screen.
    /// Forward with a display, the Render thread takes the next queued frame, without a seek; otherwise, and backward,
    /// seeks to it. Only pauses while a seek is in progress, so a held key steps as fast as frames decode, forward at the
    /// end, or without video.
    func stepFrame(_ request: FrameStepRequest) throws {
        guard let pipeline = seekablePipeline else { throw EngineError.notLoaded }
        let forward: Bool
        switch request.frames {
        case 1: forward = true
        case -1: forward = false
        default:
            assertionFailure("Unhandled frame-step \(request.frames)")
            return
        }
        // Backward always seeks; forward takes queued frames.
        guard forward || pipeline.isSeekable else { throw EngineError.notSeekable }
        try player.set(.playbackPaused, to: true)
        guard state != .seeking, !(forward && state == .ended) else { return }
        // Not a seek: no `seeking` state and no `seek` or `playbackRestart` event (mpv); the monitor publishes the position.
        if forward, let binding {
            monitor.frameStepRequested()
            if pipeline.requestFrameStep() {
                binding.activate()
                seekStalledFrameSteps()
                return
            }
        }
        stepFrameBySeeking(pipeline, forward: forward)
    }

    private func stepFrameBySeeking(_ pipeline: MediaPipeline, forward: Bool) {
        let paused = pauseBeforeSeek(pipeline)
        guard let target = pipeline.stepFrame(forward: forward) else { return }
        didSeek(pipeline, to: target, paused: paused)
    }

    /// The pipeline, if the state allows a seek.
    private var seekablePipeline: MediaPipeline? {
        [.ready, .playing, .paused, .ended, .seeking].contains(state) ? pipeline : nil
    }

    /// Before `pipeline` begins a seek: stops playback if paused; returns whether paused. No clock write after the seek's
    /// hold while paused (`SyncControllerTests.firstFrameHoldSurvivesAPauseBeforeTheSeekOnly`,
    /// `PausedSeekTests.writesNoClockAfterTheHold`).
    private func pauseBeforeSeek(_ pipeline: MediaPipeline) -> Bool {
        let paused = player.value(of: .playbackPaused)
        if paused { stopPlayback(pipeline) }
        return paused
    }

    /// After `pipeline` began a seek to `clamped`; `pauseBeforeSeek` returned `paused`.
    private func didSeek(_ pipeline: MediaPipeline, to clamped: MediaTime, paused: Bool) {
        seekTarget = clamped
        if !paused { startPlayback(pipeline) }
        binding?.setRestarting(true)
        binding?.activate()

        transition(.seek(paused: paused))
        monitor.beginInterval(FlowSignpost.seek)
        monitor.beginRestart()
        player.publish(.playbackPosition, clamped)
        player.emit(.seek(clamped))
    }

    /// Unloads the media.
    func stop() async {
        loads.cancel()
        let wasLoaded = pipeline != nil
        await unload()
        resetMediaProperties(path: nil)
        transition(.stop)
        if wasLoaded { player.emit(.endFile(.stopped)) }
    }

    /// Every caller checks the state first, so a rejected transition is a bug in the session. Publishes
    /// `playback.state`; callers publish the other properties first (docs/architecture/player-api.md#commands-and-properties).
    private func transition(_ transition: PlaybackTransition) {
        let from = state
        if !machine.apply(transition) {
            FlowLog.engine.publish(.fault, "invalid transition \(String(describing: transition)) from \(from.rawValue)")
            assertionFailure("Invalid transition \(transition) from \(from)")
        }
        player.publish(.playbackState, state)
    }
}

// MARK: Teardown and failures

extension PlayerSession {
    private func unload() async {
        await Self.release(detachMedia())
    }

    /// Takes the media from the session, so no command, event, or property change reaches it; `release` it afterwards.
    func detachMedia() -> (pipeline: MediaPipeline, binding: DisplayBinding?)? {
        loads.unloaded()
        reopenCancellation?.cancel()
        reopenCancellation = nil
        monitor.cancel()
        seekTarget = nil
        eventPolicy.reset()
        thumbnails.setMedia(nil, format: nil)
        guard let pipeline else { return nil }
        let binding = binding
        self.pipeline = nil
        self.binding = nil
        return (pipeline, binding)
    }

    /// Stops what `detachMedia()` took and waits for its threads.
    static func release(_ media: (pipeline: MediaPipeline, binding: DisplayBinding?)?) async {
        await media?.binding?.unbind()
        await media?.pipeline.shutdown()
    }

    /// Every caller has already unloaded or detached the media, so clear its properties like `stop()`.
    func fail(_ error: any Error) {
        let failure = PlayerError(error)
        FlowLog.engine.publish(.error, "failed: \(failure.code.rawValue): \(failure.detail)")
        resetMediaProperties(path: nil, error: failure)
        transition(.fail)
        player.emit(.endFile(.error(failure)))
    }

    /// A data-plane failure, decoder reset, audio output format change, or passthrough change (`PipelineEventPolicy`),
    /// after the pipeline's commands before it.
    /// Threads start in `build`, so an event can come before its `load` holds the pipeline; `loads` holds it until then.
    func handle(_ event: PipelineEvent, from ticket: LoadCoordinator.Ticket) {
        guard loads.admit(event, from: ticket), let pipeline else { return }
        pipeline.commands.enqueue { [weak self] in await self?.apply(event, to: pipeline, from: ticket) }
    }

    private func apply(_ event: PipelineEvent, to pipeline: MediaPipeline, from ticket: LoadCoordinator.Ticket) async {
        guard loads.isLoaded(ticket), pipeline === self.pipeline else { return }
        do {
            try await eventPolicy.apply(event, to: pipeline)
        } catch {
            guard loads.isLoaded(ticket) else { return }
            let media = detachMedia()
            fail(error)
            await Self.release(media)
        }
    }

    /// Decodes again from the position in a new generation, after a decoder fallback, reset, or format change. Not a
    /// seek: no `seek` event, and the state stays; a load or seek pending restarts on the new generation, landing where
    /// it would have.
    func restartDecoding(_ pipeline: MediaPipeline) {
        guard pipeline === self.pipeline else { return }
        // A fallback video decoder may output another format.
        setSource(of: pipeline)
        pipeline.restartDecoding(pending: seekTarget != nil)
        // Shows the new generation's first frame while paused.
        binding?.activate()
        monitor.generationChanged()
    }

    /// Has the display compile for `pipeline`'s video output, if it is loaded.
    private func setSource(of pipeline: MediaPipeline) {
        guard pipeline === self.pipeline, let source = pipeline.video?.source else { return }
        binding?.setSource(source)
    }
}

extension PlayerSession {
    /// `ComponentStore` snapshot for `MediaPipelineBuilder.build`, decoding video for `route`'s runtime; events reach
    /// `handle` tagged with the load's `ticket`.
    private func request(
        for request: LoadRequest,
        subtitleTrack: SubtitleTrackChoice,
        route: DisplayRoute?,
        ticket: LoadCoordinator.Ticket
    ) -> PipelineRequest {
        PipelineRequest(
            url: request.url,
            start: request.start ?? .zero,
            store: store,
            subtitleTrack: subtitleTrack,
            subtitleAdjustment: subtitleAdjustment,
            audioPassthrough: allowsAudioPassthrough,
            displayRuntime: route?.runtime,
            acceptedPixelFormats: Self.acceptedPixelFormats(display: route?.runtime),
            displayFramesInFlight: route?.runtime.maxFramesInFlight ?? 0,
            frameNodes: player.value(of: .renderFrameNodes),
            configuration: configuration,
            hostClock: hostClock,
            statistics: statistics
        ) { [weak self] event in
            Task { @MainActor in self?.handle(event, from: ticket) }
        }
    }

    /// docs/architecture/engine.md#decoding: the layouts the display `runtime` accepts, the video decoder's `accepting` at
    /// load and on reselection without a Frame Graph; with one the first segment's are (`FramePlan.decoderFormats`).
    /// None without a runtime, so video is not decoded.
    static func acceptedPixelFormats(display runtime: (any DisplayRuntime)?) -> Set<VideoPixelFormat> {
        runtime?.acceptedPixelFormats ?? []
    }
}

// MARK: Play / pause

extension PlayerSession {
    func play() {
        guard let pipeline else { return }
        switch state {
        case .ready, .paused, .seeking:
            // Playback continues from the frame on screen, not from frames still to step to.
            pipeline.cancelFrameSteps()
            startPlayback(pipeline)
            transition(.play)
            monitor.ensurePolling()
        case .ended:
            try? seek(to: .zero, mode: .exact)
        default:
            break
        }
    }

    func pause() {
        guard let pipeline else { return }
        switch state {
        case .playing:
            stopPlayback(pipeline)
            transition(.pause)
            publishPosition()
        case .ready:
            transition(.pause)
        case .seeking:
            stopPlayback(pipeline)
            transition(.pause)
        default:
            break
        }
    }

    /// The display renders continuously while playing; paused, vsync stops once the current generation is on screen
    /// (PERF-04).
    private func startPlayback(_ pipeline: MediaPipeline) {
        pipeline.play()
        binding?.activate()
    }

    private func stopPlayback(_ pipeline: MediaPipeline) {
        pipeline.pause()
    }
}

// MARK: Display

extension PlayerSession {
    /// The `binding` phase; `nil` without video or a presenter.
    private func bindDisplay(_ pipeline: MediaPipeline, route: DisplayRoute?, ticket: LoadCoordinator.Ticket) async throws -> DisplayBinding? {
        guard let route, let video = pipeline.videoStream else { return nil }
        loads.bind(ticket, pipeline)
        let nodes = offeredDisplayNodes
        let (options, pacing) = (DisplayOptions(player, nodes: nodes), PacingOptions(player))
        return try await display.bind(video, route: route, nodes: nodes, options: options, pacing: pacing) { !isShutDown && loads.isCurrent(ticket) }
    }

    /// Display target, `video.rotate`, a color adjustment, or a property a node reads changed.
    func recompileDisplay() {
        guard let binding else { return }
        binding.recompile(options: DisplayOptions(player, nodes: binding.nodes))
    }
}

// MARK: Monitor

extension PlayerSession {
    private var monitorSubject: PlaybackMonitor.Subject? {
        guard let pipeline else { return nil }
        return PlaybackMonitor.Subject(
            pipeline: pipeline, machine: machine, displaying: binding?.plan != nil, stepping: pipeline.hasPendingFrameSteps
        )
    }

    private func observeMonitor() {
        monitor.observe { [weak self] poll in
            guard let self, let pipeline else { return }
            if poll.restarted { restarted(pipeline) }
            if poll.ended { reachEnd(pipeline) }
        }
        monitor.observe { [weak self] _ in self?.publishPosition() }
        monitor.observe { [weak self] _ in self?.seekStalledFrameSteps() }
        monitor.observe { [weak self] poll in
            guard let self, state == .playing else { return }
            binding?.judgeSlowNodes(after: poll.interval)
        }
    }

    /// A forward frame step waits for a frame the paused pipeline cannot decode (`MediaPipeline.frameStepsStalled`): seek to
    /// it instead, which also moves audio to it. Cancels the steps, then seeks once the Render thread finished the vsync
    /// in progress, if a step is still not done.
    private func seekStalledFrameSteps() {
        guard let pipeline, let binding, state == .paused || state == .ready, pipeline.frameStepsStalled else { return }
        let generation = pipeline.generation
        let requested = pipeline.cancelFrameSteps()
        // The check cannot see a packet being decoded: the Render thread may take its frame for a step meanwhile and
        // publish `shownFrame` only after it, so a seek from it now could pass the step's frame. A step requested during
        // the wait is lost to the seek.
        Task { @MainActor [weak self] in
            await binding.settleFrameSteps()
            guard let self, self.pipeline === pipeline, pipeline.generation == generation, state == .paused || state == .ready else { return }
            // No step waits, so the monitor may stop before publishing the step's position.
            guard !pipeline.frameStepsDone(requested, in: generation) else { return publishPosition() }
            stepFrameBySeeking(pipeline, forward: true)
        }
    }

    private func restarted(_ pipeline: MediaPipeline) {
        if state == .seeking { transition(.seekCompleted) }
        seekTarget = nil
        binding?.setRestarting(false)
        FlowLog.engine.publish(.default, "playback restart at \(pipeline.position.seconds) s, state \(state.rawValue)")
        player.emit(.playbackRestart)
    }

    private func reachEnd(_ pipeline: MediaPipeline) {
        stopPlayback(pipeline)
        transition(.reachEnd)
        // Keep the last frame and require `play` to restart (mpv keep-open).
        player.publish(.playbackPaused, true)
        publishPosition()
        player.emit(.endFile(.endOfFile))
    }

    private func publishPosition() {
        guard let pipeline else { return }
        player.publish(.playbackPosition, pipeline.position)
    }
}
