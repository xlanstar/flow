import CoreFoundation
public import CoreVideo
public import FlowDiagnostics
public import FlowMedia
public import FlowModuleAPI
public import FlowPlayerAPI
import Foundation
public import IOSurface
public import Synchronization

public final class MockPresenterFactory: PresenterFactory, Sendable {
    public let id: String
    public let presenters = Mutex<[MockPresenter]>([])
    /// Seconds between vsyncs; long intervals model a throttled display link (occluded window).
    public let vsyncInterval: Double
    /// Seconds `setFrameRateRange` blocks the Render thread, holding a load inside its display setup.
    public let frameRateRequestDelay: Double
    /// Holds `setFrameRateRange` on the Render thread until opened, like `frameRateRequestDelay`.
    public let frameRateGate: MockGate?
    /// The session's: vsyncs come in real time but carry its time.
    public let hostClock: any HostClock

    public init(
        id: String = "mock-presenter",
        vsyncInterval: Double = 1.0 / 120,
        frameRateRequestDelay: Double = 0,
        frameRateGate: MockGate? = nil,
        hostClock: any HostClock = SystemHostClock()
    ) {
        self.id = id
        self.vsyncInterval = vsyncInterval
        self.frameRateRequestDelay = frameRateRequestDelay
        self.frameRateGate = frameRateGate
        self.hostClock = hostClock
    }

    @MainActor
    public func make(_ surface: PresentationSurface, client: any PresenterClient) throws -> any Presenter {
        let presenter = MockPresenter(
            factoryID: id,
            client: client,
            vsyncInterval: vsyncInterval,
            frameRateRequestDelay: frameRateRequestDelay,
            frameRateGate: frameRateGate,
            hostClock: hostClock
        )
        presenters.withLock { $0.append(presenter) }
        return presenter
    }

    public var last: MockPresenter? { presenters.withLock { $0.last } }
}

/// Fires vsync (120 Hz by default) from a run loop timer on the thread that called `startVSync` (the Render thread).
// @unchecked: `timer` is touched only on the Render thread.
public final class MockPresenter: Presenter, @unchecked Sendable {
    /// The `MockPresenterFactory` that made it.
    public let factoryID: String
    public let client: any PresenterClient
    public let vsyncInterval: Double
    public let frameRateRequestDelay: Double
    private let frameRateGate: MockGate?
    private let hostClock: any HostClock
    public let active = Atomic<Bool>(false)
    public let starts = Atomic<Int>(0)
    /// The last `setFrameRateRange`.
    public let frameRateRange = Mutex<FrameRateRange?>(nil)
    /// `setFrameRateRange` calls.
    public let frameRateRequests = Atomic<Int>(0)
    /// Every `setFrameRateRange`, in order.
    public let frameRateRanges = Mutex<[FrameRateRange]>([])
    /// Every `apply`, in order.
    public let appliedOutputs = Mutex<[DisplayPlan.Output]>([])
    /// Holds the Render thread at each vsync before the client gets it, until opened; `nil` lets vsync through.
    public let vsyncGate = Mutex<MockGate?>(nil)
    private let state = Mutex(DisplayTarget(size: PixelSize(width: 640, height: 360), refreshRateRange: 120...120))
    private var timer: CFRunLoopTimer?

    init(
        factoryID: String,
        client: any PresenterClient,
        vsyncInterval: Double,
        frameRateRequestDelay: Double,
        frameRateGate: MockGate?,
        hostClock: any HostClock
    ) {
        self.factoryID = factoryID
        self.client = client
        self.vsyncInterval = vsyncInterval
        self.frameRateRequestDelay = frameRateRequestDelay
        self.frameRateGate = frameRateGate
        self.hostClock = hostClock
    }

    public func startVSync() {
        guard timer == nil else { return }
        let interval = vsyncInterval
        let nanoseconds = Int64(interval * 1e9)
        let client = client
        let hostClock = hostClock
        let timer = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + interval, interval, 0, 0) { [weak self] _ in
            self?.vsyncGate.withLock { $0 }?.pass()
            let now = hostClock.now()
            client.vsync(VSyncTiming(targetTime: now, presentationTime: now.advanced(by: nanoseconds), interval: nanoseconds))
        }
        CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, .defaultMode)
        self.timer = timer
        active.store(true, ordering: .releasing)
        starts.wrappingAdd(1, ordering: .relaxed)
    }

    public func stopVSync() {
        guard let timer else { return }
        CFRunLoopTimerInvalidate(timer)
        self.timer = nil
        active.store(false, ordering: .releasing)
    }

    public func setFrameRateRange(_ range: FrameRateRange) {
        // One lock: a test that sees any of the three change finds all of them changed.
        frameRateRange.withLock {
            frameRateRanges.withLock { $0.append(range) }
            frameRateRequests.wrappingAdd(1, ordering: .relaxed)
            $0 = range
        }
        if frameRateRequestDelay > 0 { Thread.sleep(forTimeInterval: frameRateRequestDelay) }
        frameRateGate?.pass()
    }

    public func apply(_ output: DisplayPlan.Output) {
        appliedOutputs.withLock { $0.append(output) }
    }

    public var target: DisplayTarget { state.withLock { $0 } }

    /// Changes the target and notifies the client if it changed, as a real presenter does (resize, screen change).
    public func updateTarget(_ change: (inout DisplayTarget) -> Void) {
        let changed = state.withLock { target in
            let old = target
            change(&target)
            return target != old
        }
        if changed { client.displayTargetDidChange() }
    }
}

/// Draws `MockPresenter`s by recording what would be rendered.
public final class MockDisplayRuntime: DisplayRuntime {
    public struct UnsupportedPresenter: Error {}

    public let id: RuntimeID
    public let acceptedPixelFormats: Set<VideoPixelFormat>
    public let supportedSteps: Set<DisplayStep.Kind>
    public let maxFramesInFlight: Int
    /// Factory ids of the `MockPresenter`s it accepts; `nil` accepts all.
    public let presenterIDs: Set<String>?
    /// Every plan a pipeline was made for, across connections.
    public let plans = Mutex<[DisplayPlan]>([])
    /// Shared across pipelines so recompiles keep counting.
    public let renders = RenderLog()
    /// Resizes a `MockPresenter`'s target inside `makePipeline`, as a window resize racing the load would.
    public let resizesTarget: PixelSize?
    /// `makePipeline` throws for plans with an `overlay` step, as a runtime without overlay support would.
    public let rejectsOverlays: Bool
    /// `makePipeline` throws for plans with a `node` step, as a runtime that cannot run the nodes would.
    public let rejectsNodes: Atomic<Bool>
    /// Ids of the nodes given to each `makePipeline` that succeeded, in order.
    public let nodes = Mutex<[[String]]>([])
    /// The contexts of the `MockShaderNode` states given to each `makePipeline` that succeeded, in order; `nil` for a
    /// state of another node.
    public let stateContexts = Mutex<[[NodeContext?]]>([])
    /// `connect` calls.
    public let connections = Atomic<Int>(0)
    /// Whether each released connection was released on the main thread, in release order.
    public let releasesOnMainThread = Mutex<[Bool]>([])
    /// Each `releaseIdleResources` call, across connections, in call order.
    public let idleReleases = Mutex<[IdleRelease]>([])
    /// Plans `isPipelinePrepared` reports unprepared until `preparePipeline` prepared them, as a runtime that compiles
    /// what they need would; `nil` for none.
    public let requiresPreparation: (@Sendable (DisplayPlan) -> Bool)?
    /// Holds each `preparePipeline` until opened; `nil` lets it through.
    public let preparationGate: MockAsyncGate?
    /// The plan of each `preparePipeline` call, in call order.
    public let preparations = Mutex<[DisplayPlan]>([])
    /// Plans `preparePipeline` finished, in order.
    public let prepared = Mutex<[DisplayPlan]>([])
    /// What each connection's `passTimes(for:)` reports for its last pipeline's plan, by pass; a GPU runtime's timing.
    public let passTimes = Mutex<[DisplayPassTime]>([])

    /// A `releaseIdleResources` call.
    public struct IdleRelease: Sendable, Equatable {
        public var onMainThread: Bool
        /// Pipelines of the connection still alive at the call.
        public var livePipelines: Int

        public init(onMainThread: Bool, livePipelines: Int) {
            self.onMainThread = onMainThread
            self.livePipelines = livePipelines
        }
    }

    public init(
        id: String = "mock-runtime",
        presenterIDs: Set<String>? = nil,
        acceptedPixelFormats: Set<VideoPixelFormat> = Set(VideoPixelFormat.allCases),
        supportedSteps: Set<DisplayStep.Kind> = Set(DisplayStep.Kind.allCases),
        maxFramesInFlight: Int = 2,
        resizesTarget: PixelSize? = nil,
        rejectsOverlays: Bool = false,
        rejectsNodes: Bool = false,
        requiresPreparation: (@Sendable (DisplayPlan) -> Bool)? = nil,
        preparationGate: MockAsyncGate? = nil
    ) {
        self.id = RuntimeID(id)
        self.requiresPreparation = requiresPreparation
        self.preparationGate = preparationGate
        self.presenterIDs = presenterIDs
        self.acceptedPixelFormats = acceptedPixelFormats
        self.supportedSteps = supportedSteps
        self.maxFramesInFlight = maxFramesInFlight
        self.resizesTarget = resizesTarget
        self.rejectsOverlays = rejectsOverlays
        self.rejectsNodes = Atomic(rejectsNodes)
    }

    public func accepts(_ presenter: any Presenter) -> Acceptance {
        guard let presenter = presenter as? MockPresenter else { return .rejected(reason: "not a mock presenter") }
        if let presenterIDs, !presenterIDs.contains(presenter.factoryID) { return .rejected(reason: "\(presenter.factoryID) is not listed") }
        return .accepted
    }

    public func connect(_ presenter: any Presenter) throws -> any DisplayConnection {
        guard accepts(presenter) == .accepted, let presenter = presenter as? MockPresenter else { throw UnsupportedPresenter() }
        connections.wrappingAdd(1, ordering: .relaxed)
        return MockDisplayConnection(runtime: self, presenter: presenter)
    }

    public func isPipelinePrepared(for plan: DisplayPlan, nodes: [any ShaderNode]) -> Bool {
        guard let requiresPreparation, requiresPreparation(plan) else { return true }
        return prepared.withLock { $0.contains(plan) }
    }

    public func preparePipeline(for plan: DisplayPlan, nodes: [any ShaderNode]) async {
        preparations.withLock { $0.append(plan) }
        await preparationGate?.wait()
        prepared.withLock { $0.append(plan) }
    }
}

/// Holds `wait()` callers until opened, without blocking a thread as `MockGate` does; for async code.
public final class MockAsyncGate: Sendable {
    private struct State {
        var opened = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    public init() {}

    /// Lets waiting and later callers through.
    public func open() {
        let waiters = state.withLock { state in
            state.opened = true
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters {
            waiter.resume()
        }
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let opened = state.withLock { state in
                if !state.opened { state.waiters.append(continuation) }
                return state.opened
            }
            if opened { continuation.resume() }
        }
    }
}

/// Its pipelines hold it, as a GPU runtime's would; the release thread shows whether one of them was its last owner.
public final class MockDisplayConnection: DisplayConnection, Sendable {
    let runtime: MockDisplayRuntime
    let presenter: MockPresenter
    private let framesSubmitted = Atomic<UInt64>(0)
    private let passesEncoded = Atomic<UInt64>(0)
    private let lastPassCount = Atomic<Int>(0)
    /// Pipelines made and not yet released.
    let livePipelines = Atomic<Int>(0)
    /// The plan of the last pipeline made.
    private let lastPlan = Mutex<DisplayPlan?>(nil)

    init(runtime: MockDisplayRuntime, presenter: MockPresenter) {
        self.runtime = runtime
        self.presenter = presenter
    }

    deinit {
        let onMain = Thread.isMainThread
        runtime.releasesOnMainThread.withLock { $0.append(onMain) }
    }

    public func makePipeline(_ plan: DisplayPlan, nodes: [any ShaderNode], states: [(any NodeState)?]) throws -> any DisplayPipeline {
        if runtime.rejectsOverlays, plan.passes.contains(where: { $0.overlay != nil }) {
            throw MockError(description: "overlay not supported")
        }
        if runtime.rejectsNodes.load(ordering: .relaxed), !nodes.isEmpty {
            throw MockError(description: "nodes not supported")
        }
        if let size = runtime.resizesTarget {
            presenter.updateTarget { $0.size = size }
        }
        runtime.plans.withLock { $0.append(plan) }
        runtime.nodes.withLock { $0.append(nodes.map(\.descriptor.id)) }
        runtime.stateContexts.withLock { $0.append(states.map { ($0 as? MockShaderNode.State)?.context }) }
        lastPlan.withLock { $0 = plan }
        return MockDisplayPipeline(plan: plan, states: states, connection: self)
    }

    public func releaseIdleResources() {
        let release = MockDisplayRuntime.IdleRelease(onMainThread: Thread.isMainThread, livePipelines: livePipelines.load(ordering: .acquiring))
        runtime.idleReleases.withLock { $0.append(release) }
    }

    /// Every render counts as a submitted frame with the plan's passes.
    public var statistics: DisplayCounters {
        DisplayCounters(
            framesSubmitted: framesSubmitted.load(ordering: .relaxed),
            passesEncoded: passesEncoded.load(ordering: .relaxed),
            lastPassCount: lastPassCount.load(ordering: .relaxed)
        )
    }

    /// `MockDisplayRuntime.passTimes`, for the last pipeline's plan.
    public func passTimes(for plan: DisplayPlan) -> [DisplayPassTime] {
        guard lastPlan.withLock({ $0 == plan }) else { return [] }
        return runtime.passTimes.withLock { $0 }
    }

    func recordRender(passes: Int) {
        framesSubmitted.wrappingAdd(1, ordering: .relaxed)
        passesEncoded.wrappingAdd(UInt64(passes), ordering: .relaxed)
        lastPassCount.store(passes, ordering: .relaxed)
    }
}

/// What the Render thread drew; read from tests.
public final class RenderLog: Sendable {
    public struct Entry: Sendable {
        public var pts: MediaTime
        public var generation: UInt32
        public var surfaceID: IOSurfaceID?
        public var pixelFormat: OSType
        public var size: PixelSize
        public var fields: FrameFields
        /// The overlay drawn over the frame.
        public var overlay: IOSurfaceID?
        /// Plane 0's sample (Y' of Y'CbCr layouts) at `RenderLog.codePoint`, unshifted; `nil` if the frame is smaller.
        public var codeLuma: Int?
    }

    /// Inside the block where `scripts/make-fixtures.sh`'s `FIELD_CODE` marks each source frame or field.
    public static let codePoint = (x: 32, y: 8)

    public let count = Atomic<Int>(0)
    public let lastPTS = Atomic<Int64>(-1)
    public let lastGeneration = Atomic<UInt32>(0)
    /// Frames rendered after a newer generation had already been rendered.
    public let generationRegressions = Atomic<Int>(0)
    public let firstPTSByGeneration = Mutex<[UInt32: Int64]>([:])
    private let entries = Mutex<[Entry]>([])

    func record(_ frame: VideoFrame, overlay: OverlayFrame?) {
        if frame.generation < lastGeneration.load(ordering: .relaxed) {
            generationRegressions.wrappingAdd(1, ordering: .relaxed)
        }
        firstPTSByGeneration.withLock { map in
            if map[frame.generation] == nil { map[frame.generation] = frame.pts.nanoseconds }
        }
        let surface = CVPixelBufferGetIOSurface(frame.pixelBuffer)?.takeUnretainedValue()
        let entry = Entry(
            pts: frame.pts,
            generation: frame.generation,
            surfaceID: surface.map(IOSurfaceGetID),
            pixelFormat: CVPixelBufferGetPixelFormatType(frame.pixelBuffer),
            size: PixelSize(width: CVPixelBufferGetWidth(frame.pixelBuffer), height: CVPixelBufferGetHeight(frame.pixelBuffer)),
            fields: frame.fields,
            overlay: overlay.flatMap { CVPixelBufferGetIOSurface($0.image)?.takeUnretainedValue() }.map(IOSurfaceGetID),
            codeLuma: Self.codeLuma(of: frame.pixelBuffer)
        )
        entries.withLock { $0.append(entry) }
        // After the entry: a test that sees the frame as the last one finds it in `snapshot`.
        lastGeneration.store(frame.generation, ordering: .releasing)
        lastPTS.store(frame.pts.nanoseconds, ordering: .releasing)
        count.wrappingAdd(1, ordering: .relaxed)
    }

    /// Every rendered frame, in render order.
    public var snapshot: [Entry] { entries.withLock { $0 } }

    private static func codeLuma(of buffer: CVPixelBuffer) -> Int? {
        let (x, y) = codePoint
        let planar = CVPixelBufferIsPlanar(buffer)
        let width = planar ? CVPixelBufferGetWidthOfPlane(buffer, 0) : CVPixelBufferGetWidth(buffer)
        let height = planar ? CVPixelBufferGetHeightOfPlane(buffer, 0) : CVPixelBufferGetHeight(buffer)
        guard x < width, y < height else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = planar ? CVPixelBufferGetBaseAddressOfPlane(buffer, 0) : CVPixelBufferGetBaseAddress(buffer)
        let stride = planar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) : CVPixelBufferGetBytesPerRow(buffer)
        guard let base else { return nil }
        let bytes = VideoPixelFormat(cvPixelFormat: CVPixelBufferGetPixelFormatType(buffer))?.bytesPerSample ?? 1
        let offset = y * stride + x * bytes
        return bytes == 1 ? Int(base.load(fromByteOffset: offset, as: UInt8.self)) : Int(base.load(fromByteOffset: offset, as: UInt16.self))
    }
}

public final class MockDisplayPipeline: DisplayPipeline, Sendable {
    public let plan: DisplayPlan
    /// Held as a GPU runtime's pipeline holds them.
    private let states: [(any NodeState)?]
    private let connection: MockDisplayConnection

    init(plan: DisplayPlan, states: [(any NodeState)?], connection: MockDisplayConnection) {
        self.plan = plan
        self.states = states
        self.connection = connection
        connection.livePipelines.wrappingAdd(1, ordering: .relaxed)
    }

    deinit {
        connection.livePipelines.wrappingSubtract(1, ordering: .releasing)
    }

    @discardableResult
    public func render(_ frame: VideoFrame, overlay: OverlayFrame?, for vsync: VSyncTiming) -> RenderResult {
        connection.runtime.renders.record(frame, overlay: overlay)
        connection.recordRender(passes: plan.passes.count)
        return .committed
    }
}

/// A shader node of `runtime` that keeps its input spec (at `scale`, resamples to `NodeContext.scaledSize`), for the
/// Display Graph's scheduling; with `properties`, left out while the first of them is 0 or missing, like an effect whose
/// strength is off. Each `configure` returns a `State` of its context.
public final class MockShaderNode: ShaderNode {
    public struct Off: Error {}

    /// The node's state for one plan, counted in `liveStates` while it lives.
    public final class State: NodeState {
        public let context: NodeContext
        private let node: MockShaderNode

        init(context: NodeContext, node: MockShaderNode) {
            self.context = context
            self.node = node
            node.liveStates.wrappingAdd(1, ordering: .relaxed)
        }

        deinit {
            node.liveStates.wrappingSubtract(1, ordering: .releasing)
        }
    }

    public let descriptor: NodeDescriptor
    public let runtime: RuntimeID
    /// `NodeContext.properties` of each `configure`.
    public let configured = Mutex<[[String: PropertyValue]]>([])
    /// `NodeContext.arguments` of each `configure`.
    public let configuredArguments = Mutex<[[String: PropertyValue]]>([])
    /// `State`s not yet released.
    public let liveStates = Atomic<Int>(0)

    public init(
        _ id: String,
        at hook: Hook = .main,
        runtime: RuntimeID = RuntimeID("mock-runtime"),
        properties: [String] = [],
        isSampler: Bool = false,
        bindings: [DisplayTextureName] = [],
        savedTexture: DisplayTextureName? = nil
    ) {
        descriptor = NodeDescriptor(
            id: id,
            placement: .display(hook),
            isSampler: isSampler,
            properties: properties,
            bindings: bindings,
            savedTexture: savedTexture
        )
        self.runtime = runtime
    }

    public func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        configured.withLock { $0.append(context.properties) }
        configuredArguments.withLock { $0.append(context.arguments) }
        if let name = descriptor.properties.first, (context.properties[name].flatMap(Double.init(propertyValue:)) ?? 0) == 0 {
            throw Off()
        }
        let state = State(context: context, node: self)
        guard descriptor.placement == .display(.scale) else { return NodeTextures(output: input, state: state) }
        let output = NodeSpec(texture: TextureSpec(size: context.scaledSize, pixelFormat: input.texture.pixelFormat))
        return NodeTextures(output: output, state: state)
    }

    public func setQuality(_ level: Int) {}
}

/// A Display node type whose entries make a `MockShaderNode` of the type's id at each of `hooks`, in order; it records
/// each `make` and `update`, and `update` answers `updates`.
public final class MockDisplayNodeType: NodeType {
    public let id: String
    public let title: LocalizedStringResource
    public let runtime: RuntimeID
    public let parameters: [NodeParameter]
    public let hooks: [Hook]
    public let updates: Bool
    public let failsToMake: Bool
    /// Holds each `make` until opened.
    public let gate: MockGate?
    /// The arguments of each `make` that began, and the nodes of each that returned.
    public let makes = Mutex<[[String: PropertyValue]]>([])
    public let made = Mutex<[[MockShaderNode]]>([])
    /// Whether any `make` ran on the main thread, which the contract forbids.
    public let madeOnMainThread = Atomic(false)
    /// The arguments of each `update`.
    public let updated = Mutex<[[String: PropertyValue]]>([])

    public init(
        _ id: String,
        at hooks: [Hook] = [.main],
        runtime: RuntimeID = RuntimeID("mock-runtime"),
        parameters: [NodeParameter] = [],
        updates: Bool = false,
        failsToMake: Bool = false,
        gate: MockGate? = nil
    ) {
        self.id = id
        title = LocalizedStringResource(stringLiteral: id)
        self.runtime = runtime
        self.parameters = parameters
        self.hooks = hooks
        self.updates = updates
        self.failsToMake = failsToMake
        self.gate = gate
    }

    public var graph: NodeGraph { .display }

    public func make(_ arguments: [String: PropertyValue]) throws -> [any RenderNode] {
        makes.withLock { $0.append(arguments) }
        if Thread.isMainThread { madeOnMainThread.store(true, ordering: .relaxed) }
        gate?.pass()
        if failsToMake { throw MockError(description: "\(id) cannot make nodes") }
        let nodes = hooks.map { MockShaderNode(id, at: $0, runtime: runtime) }
        made.withLock { $0.append(nodes) }
        return nodes
    }

    @MainActor public func update(_ nodes: [any RenderNode], with arguments: [String: PropertyValue]) -> Bool {
        updated.withLock { $0.append(arguments) }
        return updates
    }
}
