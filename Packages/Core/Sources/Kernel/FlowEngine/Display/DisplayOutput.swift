import FlowComponents
import FlowDiagnostics
import FlowGraph
import FlowMedia
import FlowModuleAPI

/// The presenter and display runtime that show one media's video, chosen before the media is built so the video
/// decoder can be made for the runtime (docs/architecture/rendering.md#runtime-interface).
@MainActor
struct DisplayRoute {
    let presenter: any Presenter
    let presenterID: String
    let runtime: any DisplayRuntime
    /// `runtime`'s connection to `presenter`, and the bindings drawing through it.
    let bindings: ConnectionBindings
    let bridge: PresenterBridge
    /// The presenter factories tried for the surface; those that failed stay skipped.
    var presenters = ComponentSelector(.presenter)
    /// The runtimes tried for the presenter; those that failed stay skipped.
    var runtimes = ComponentSelector(.displayRuntime)

    var connection: any DisplayConnection { bindings.connection }
}

/// The bindings drawing through one `DisplayConnection`. When the last one unbinds, every pipeline made from the
/// connection has been released, so it releases what drawing held (`DisplayConnection.releaseIdleResources`); a new
/// pipeline for the same media keeps its binding, so window resizes do not release anything.
@MainActor
final class ConnectionBindings {
    let connection: any DisplayConnection
    // A set, not a count: a binding that unbinds twice, or never bound, cannot release the connection under another.
    private var bound: Set<ObjectIdentifier> = []

    init(_ connection: any DisplayConnection) {
        self.connection = connection
    }

    /// Before `binding` hands its first pipeline to the Render thread.
    func insert(_ binding: ObjectIdentifier) {
        bound.insert(binding)
    }

    /// After `binding`'s loop released its pipeline on the Render thread.
    func remove(_ binding: ObjectIdentifier) {
        guard bound.remove(binding) != nil, bound.isEmpty else { return }
        connection.releaseIdleResources()
    }
}

/// The session's video output: the Render thread, the attached surface, and its presenter paired with a display runtime.
/// Each loaded media's video is bound to it by a `DisplayBinding` (docs/architecture/rendering.md#setup).
@MainActor
final class DisplayOutput {
    /// The display target changed; the current binding should recompile.
    var onTargetChange: () -> Void = {}

    private let statistics: PlaybackStatistics
    /// Outlives presenters, like `statistics`.
    private let latency: PresentationLatencyEstimator
    private var renderThread: RenderThread?
    /// Kept to make a presenter again when the current one's module is disabled.
    private var surface: PresentationSurface?
    private var route: DisplayRoute?
    private var isShutDown = false

    init(statistics: PlaybackStatistics, latency: PresentationLatencyEstimator) {
        self.statistics = statistics
        self.latency = latency
    }

    var threadID: UInt64? { renderThread?.threadID }

    /// The runtime paired with the presenter, which the next load and the loaded media's subtitles draw with; `nil`
    /// before `attach`.
    var runtime: (any DisplayRuntime)? { route?.runtime }

    /// The paired runtime's counters for the presenter; `nil` before `attach`.
    var displayStatistics: DisplayCounters? { route?.connection.statistics }

    /// Starts the Render thread if needed, then pairs `surface` with a presenter and a display runtime: the first
    /// factory that accepts `surface` and whose presenter one of `runtimes` accepts and connects to. Loads started
    /// afterwards use the pair.
    func attach(_ surface: PresentationSurface, factories: [any PresenterFactory], runtimes: [any DisplayRuntime]) async throws {
        guard !isShutDown else { throw EngineError.shutDown }
        if renderThread == nil {
            let thread = await RenderThread.start()
            guard !isShutDown else {
                await thread.stop()
                throw EngineError.shutDown
            }
            renderThread = thread
        }
        route = try makeRoute(surface, factories: factories, runtimes: runtimes)
        self.surface = surface
    }

    /// The route for the next media; `nil` without a surface. Makes the presenter again if a load would now choose
    /// another factory (its module was disabled, or a preferred one enabled), or pairs it again if a load would now
    /// choose another runtime; those that failed for the surface stay skipped.
    /// - Throws: If no presenter and runtime can be paired again; the old pair stays for the next try.
    func prepare(factories: [any PresenterFactory], runtimes: [any DisplayRuntime]) throws -> DisplayRoute? {
        guard let surface, let route else { return nil }
        if route.presenters.preferred(factories.map(\.id)) != route.presenterID {
            self.route = try makeRoute(surface, factories: factories, runtimes: runtimes, tried: route.presenters)
        } else if preferredRuntime(of: route, runtimes) !== route.runtime {
            var paired = try Self.pair(route.presenter, id: route.presenterID, bridge: route.bridge, runtimes, tried: route.runtimes)
            paired.presenters = route.presenters
            self.route = paired
        }
        return self.route
    }

    /// Whether `prepare` would make the presenter or pair it again (docs/architecture/modules.md#enabling-and-disabling).
    func prefersOtherRoute(factories: [any PresenterFactory], runtimes: [any DisplayRuntime]) -> Bool {
        guard surface != nil, let route else { return false }
        return route.presenters.preferred(factories.map(\.id)) != route.presenterID || preferredRuntime(of: route, runtimes) !== route.runtime
    }

    /// The first of `runtimes` that accepts `route`'s presenter and has not failed for it.
    private func preferredRuntime(of route: DisplayRoute, _ runtimes: [any DisplayRuntime]) -> (any DisplayRuntime)? {
        let accepting = runtimes.filter { $0.accepts(route.presenter) == .accepted }
        let id = route.runtimes.preferred(accepting.map(\.id.rawValue))
        return accepting.first { $0.id.rawValue == id }
    }

    /// Binds `video` to `route`'s presenter, with `nodes` in the Display Graph, and starts vsync paced by
    /// `pacing`. `unbind()` the result before its media is released.
    /// - Parameter isCurrent: Whether the load still wants the display, asked after each wait for the runtime.
    /// - Throws: If the runtime cannot build a pipeline for the plan, or after `shutdown()`; `CancellationError` if
    ///   `isCurrent` turned false, before anything was applied.
    // swiftlint:disable:next function_parameter_count - What the binding starts with, as a load or a reselection reads it.
    func bind(
        _ video: VideoStream,
        route: DisplayRoute,
        nodes: [DisplayNodes.Node],
        options: DisplayOptions,
        pacing: PacingOptions,
        isCurrent: () -> Bool
    ) async throws -> DisplayBinding {
        guard let renderThread else { throw EngineError.shutDown }
        let binding = DisplayBinding(video: video, route: route, nodes: nodes, renderThread: renderThread, latency: latency, pacing: pacing)
        try await binding.start(options: options, isCurrent: isCurrent)
        return binding
    }

    /// Stops the Render thread; afterwards `attach` throws `EngineError.shutDown`. Unbind every binding first.
    func shutdown() async {
        isShutDown = true
        await renderThread?.stop()
        renderThread = nil
        surface = nil
        // After the bindings released their pipelines; this may wait for the GPU, on the main actor.
        route = nil
    }

    /// A presenter for `surface` from the first factory whose presenter one of `runtimes` connects to, skipping those
    /// that failed in `tried`.
    private func makeRoute(
        _ surface: PresentationSurface,
        factories: [any PresenterFactory],
        runtimes: [any DisplayRuntime],
        tried: ComponentSelector = ComponentSelector(.presenter)
    ) throws(EngineError) -> DisplayRoute {
        let bridge = PresenterBridge(statistics: statistics, latency: latency) { [weak self] in
            Task { @MainActor in self?.onTargetChange() }
        }
        var selector = tried
        var route = try selector.select(Candidates(factories), id: \.id) { factory in
            try Self.pair(factory.make(surface, client: bridge), id: factory.id, bridge: bridge, runtimes)
        }
        route.presenters = selector
        return route
    }

    /// Connects the first of `runtimes` that accepts `presenter`, falling back to the next one that accepts it, skipping
    /// those that failed in `tried`.
    private static func pair(
        _ presenter: any Presenter,
        id: String,
        bridge: PresenterBridge,
        _ runtimes: [any DisplayRuntime],
        tried: ComponentSelector = ComponentSelector(.displayRuntime)
    ) throws(EngineError) -> DisplayRoute {
        var accepting: [any DisplayRuntime] = []
        var declined: [String] = []
        for runtime in runtimes {
            switch runtime.accepts(presenter) {
            case .accepted: accepting.append(runtime)
            case .rejected(let reason): declined.append("\(runtime.id): \(reason)")
            }
        }
        var selector = tried
        var route = try selector.select(Candidates(accepting, declined: declined), id: \.id.rawValue) {
            try DisplayRoute(
                presenter: presenter,
                presenterID: id,
                runtime: $0,
                bindings: ConnectionBindings($0.connect(presenter)),
                bridge: bridge
            )
        }
        route.runtimes = selector
        return route
    }
}
