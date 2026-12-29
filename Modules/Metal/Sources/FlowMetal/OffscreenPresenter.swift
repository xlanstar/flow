import CoreFoundation
import Darwin
import Dispatch
import FlowDiagnostics
public import FlowMedia
public import FlowModuleAPI
import Metal
import os
import QuartzCore
import Synchronization

/// An offscreen display for `OffscreenPresenterFactory` (docs/benchmark.md#infrastructure): no window or screen needed.
///
/// ```swift
/// player.register(OffscreenPresenterFactory())
/// let surface = OffscreenSurface(size: PixelSize(width: 1920, height: 1080))
/// try await session.attach(surface.presentationSurface)
/// let statistics = surface.presenter?.statistics.snapshot()
/// ```
@MainActor
@_spi(Benchmark) public final class OffscreenSurface {
    public let size: PixelSize
    /// Virtual display refresh rate in Hz.
    public let refreshRate: Double
    /// Virtual display EDR headroom; 1 = SDR.
    public let headroom: Double
    let onPresent: OffscreenPresenter.PresentHandler?
    /// The presenter made for this surface; `nil` before it is attached.
    public private(set) weak var presenter: OffscreenPresenter?

    /// - Parameter onPresent: Called once per completed frame on a Metal thread; must not block.
    public init(
        size: PixelSize = PixelSize(width: 1920, height: 1080),
        refreshRate: Double = 60,
        headroom: Double = 1,
        onPresent: OffscreenPresenter.PresentHandler? = nil
    ) {
        self.size = size
        self.refreshRate = refreshRate
        self.headroom = headroom
        self.onPresent = onPresent
    }

    /// Pass to `PresenterFactory.make` (e.g. `PlayerSession.attach`).
    public var presentationSurface: PresentationSurface { PresentationSurface(self) }

    func attach(_ presenter: OffscreenPresenter) {
        self.presenter = presenter
    }
}

/// Creates `OffscreenPresenter`s for `OffscreenSurface`s. Not registered by `MetalModule`; register it yourself.
/// `Metal4DisplayRuntime` accepts its presenters.
@_spi(Benchmark) public final class OffscreenPresenterFactory: PresenterFactory {
    public let id = "metal.offscreen"

    public init() {}

    @MainActor
    public func make(_ surface: PresentationSurface, client: any PresenterClient) throws -> any Presenter {
        guard let surface = surface.object as? OffscreenSurface else { throw MetalError.unsupportedSurface }
        let presenter = OffscreenPresenter(
            size: surface.size,
            refreshRate: surface.refreshRate,
            headroom: surface.headroom,
            client: client,
            onPresent: surface.onPresent
        )
        surface.attach(presenter)
        return presenter
    }
}

/// A frame the GPU finished drawing offscreen.
@_spi(Benchmark) public struct OffscreenPresentation: Sendable, Equatable {
    /// `presentedTime` is the GPU completion time.
    public var frame: PresentedFrame
    /// GPU start to end, in nanoseconds.
    public var gpuTime: UInt64
}

/// `OffscreenPresenter` callback and presentation counters; lock-free, readable from any thread.
@_spi(Benchmark) public final class OffscreenStatistics: Sendable {
    public struct Snapshot: Sendable, Hashable {
        /// Virtual vsync callbacks.
        public var vsyncs: UInt64
        /// Frames committed to the GPU.
        public var framesCommitted: UInt64
        /// Frames the GPU finished and reported to the client.
        public var framesPresented: UInt64
    }

    let vsyncs = Atomic<UInt64>(0)
    let framesCommitted = Atomic<UInt64>(0)
    let framesPresented = Atomic<UInt64>(0)

    public func snapshot() -> Snapshot {
        Snapshot(
            vsyncs: vsyncs.load(ordering: .relaxed),
            framesCommitted: framesCommitted.load(ordering: .relaxed),
            framesPresented: framesPresented.load(ordering: .relaxed)
        )
    }
}

/// Presents into IOSurface-backed textures, driven by a virtual vsync (docs/benchmark.md#infrastructure); for benchmarks and CI.
/// Without one (`init(size:pixelFormat:)`), the caller renders through a pipeline and waits with `waitUntilIdle`, as
/// tests and micro benchmarks do.
///
/// Mirrors `MetalLayerPresenter` where it costs: the same pipeline and submission, three rotating targets (the
/// display link keeps 4–5 drawables), the plan's drawable format, and the callback rate the core chooses. It reports the
/// GPU completion time as the presentation time, so compositor latency is not included.
///
/// Thread ownership: device, residency set, and making targets on the control plane (`prepare`, `apply`); vsync timer,
/// the targets in use, and pending records on the Render thread; `target` and `statistics` from any thread; completions
/// on a Metal feedback thread.
// @unchecked Sendable: each mutable member is confined to the thread named in its comment; shared state is atomic or
// handed over through `posted`.
@_spi(Benchmark) public final class OffscreenPresenter: MetalPresenter, @unchecked Sendable {
    /// Called once per completed frame on a Metal feedback thread; must not block.
    public typealias PresentHandler = @Sendable (OffscreenPresentation) -> Void

    /// Targets rotated per frame.
    public static let bufferCount = 3

    /// What a committed frame shows, matched to its completion by commit order.
    private struct Pending {
        var pts: MediaTime
        var generation: UInt32
        var expectedTime: HostTime
    }

    /// `bufferCount` targets in one format.
    private final class Targets {
        let textures: [any MTLTexture]

        init(_ textures: [any MTLTexture]) {
            self.textures = textures
        }
    }

    /// Display refresh rate in Hz.
    public let refreshRate: Double
    public let statistics: OffscreenStatistics
    let frameCompletion: FrameSubmitter.Completion?
    /// `nil` without a virtual vsync.
    private let client: (any PresenterClient)?
    private let size: PixelSize
    /// One refresh of the virtual display.
    private let refreshNanoseconds: UInt64
    /// Its refreshes are at this plus whole `refreshNanoseconds`, for the presenter's lifetime, as a display's hardware
    /// vsync: restarting the timer (pause, a new interval) keeps the phase. Callbacks follow it once a frame is committed.
    private let originNanoseconds = OffscreenPresenter.now()
    /// Render thread produces at commit; the feedback thread consumes at completion.
    private let pending: SPSCRing<Pending>
    /// Frames whose completion arrived.
    private let completed: CompletionCount
    private let idle: IdleWaiter
    /// Targets made on the control plane, taken on the Render thread.
    private let posted = LatestMailbox<Targets>()

    // Control plane.
    private var device: (any MTLDevice)?
    /// Read on the Render thread once targets are posted.
    private var residency: (any MTLResidencySet)?
    /// Format `apply` asked for; targets are made in it once `prepare` gives a device.
    private var format: DisplayPixelFormat?

    // Render thread.
    private var timer: CFRunLoopTimer?
    /// `timer` ticks on the refresh grid; otherwise it brings the first frame, off the grid.
    private var onGrid = false
    /// A whole number of refreshes.
    private var intervalNanoseconds: UInt64
    /// The first refresh from `startVSync` on; callbacks are this plus whole intervals.
    private var startNanoseconds: UInt64 = 0
    private var lastTick: UInt64 = 0
    private var targets: Targets?
    private var nextBuffer = 0
    /// Frames committed.
    private var committed: UInt64 = 0
    /// Targets replaced by `posted` ones; dropped once `retiredAfter` frames completed.
    private var retired: [Targets] = []
    private var retiredAfter: UInt64 = 0

    init(
        size: PixelSize,
        refreshRate: Double,
        headroom: Double = 1,
        client: (any PresenterClient)?,
        onPresent: PresentHandler?
    ) {
        let pending = SPSCRing<Pending>(capacity: 16)
        let statistics = OffscreenStatistics()
        let completed = CompletionCount()
        self.completed = completed
        let idle = IdleWaiter()
        self.idle = idle
        frameCompletion = { gpuEndTime, gpuTime, failed in
            completed.value.wrappingAdd(1, ordering: .releasing)
            defer { idle.frameHandled() }
            // One completion per commit, in commit order.
            guard let record = pending.pop(), !failed else { return }
            let frame = PresentedFrame(
                pts: record.pts,
                generation: record.generation,
                expectedTime: record.expectedTime,
                presentedTime: HostTime(seconds: gpuEndTime)
            )
            statistics.framesPresented.wrappingAdd(1, ordering: .relaxed)
            client?.frameDidPresent(frame)
            onPresent?(OffscreenPresentation(frame: frame, gpuTime: gpuTime))
        }
        self.pending = pending
        self.statistics = statistics
        self.refreshRate = refreshRate
        self.size = size
        self.client = client
        refreshNanoseconds = UInt64(1e9 / refreshRate)
        intervalNanoseconds = refreshNanoseconds
        target = DisplayTarget(size: size, refreshRateRange: refreshRate...refreshRate, headroom: headroom)
        retired.reserveCapacity(Self.bufferCount)
    }

    /// Without a virtual vsync: draw with `connection.makePipeline(plan, nodes: []).render(...)` on one thread, then
    /// `waitUntilIdle`.
    ///
    /// ```swift
    /// let presenter = OffscreenPresenter(size: plan.output.size, pixelFormat: plan.output.pixelFormat)
    /// let connection = try runtime.connect(presenter)
    /// try connection.makePipeline(plan, nodes: []).render(frame, overlay: nil, for: vsync)
    /// presenter.waitUntilIdle()
    /// ```
    public convenience init(size: PixelSize, pixelFormat: DisplayPixelFormat = .bgra8Unorm) {
        self.init(size: size, refreshRate: 60, client: nil, onPresent: nil)
        format = pixelFormat
    }

    deinit {
        if let timer { CFRunLoopTimerInvalidate(timer) }
    }

    // MARK: Presenter

    /// Fixed: the virtual display never changes.
    public let target: DisplayTarget

    /// Control plane. Drawable format of the latest `apply`.
    var drawableFormat: DisplayPixelFormat { format ?? .bgra8Unorm }

    /// Without a virtual vsync, does nothing.
    public func startVSync() {
        guard client != nil, timer == nil else { return }
        let interval = Double(intervalNanoseconds) / 1e9
        // Until a frame is committed, as `MetalLayerPresenter`'s first-frame timer: at once, then every interval, off the
        // grid (docs/architecture/rendering.md#threads-and-components).
        onGrid = committed > 0
        var firstFire = CFAbsoluteTimeGetCurrent()
        if onGrid {
            let now = Self.now()
            let refreshes = (now - originNanoseconds + refreshNanoseconds - 1) / refreshNanoseconds
            startNanoseconds = originNanoseconds + refreshes * refreshNanoseconds
            lastTick = 0
            firstFire += Double(startNanoseconds + intervalNanoseconds - now) / 1e9
        }
        let timer = CFRunLoopTimerCreateWithHandler(nil, firstFire, interval, 0, 0) { [weak self] _ in
            self?.fire()
        }
        CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, .commonModes)
        self.timer = timer
    }

    public func stopVSync() {
        // An invalidated timer neither calls back nor wakes the thread (PERF-04).
        guard let timer else { return }
        CFRunLoopTimerInvalidate(timer)
        self.timer = nil
    }

    /// Calls back every `refreshes(per:refreshRate:)` refreshes, as a display link does.
    public func setFrameRateRange(_ range: FrameRateRange) {
        guard range.preferred > 0 else { return }
        let interval = refreshNanoseconds * UInt64(Self.refreshes(per: range.preferred, refreshRate: refreshRate))
        guard interval != intervalNanoseconds else { return }
        intervalNanoseconds = interval
        // The first-frame timer keeps its period, as `MetalLayerPresenter`'s.
        if timer != nil, onGrid {
            stopVSync()
            startVSync()
        }
    }

    /// Refreshes per callback for a preferred rate: the nearest whole number, at least 1. Callbacks stay on the refresh
    /// grid, so the audio clock repeats a 119.88 fps frame every ~8 s on 120 Hz, as on a real display.
    static func refreshes(per preferred: Double, refreshRate: Double) -> Int {
        max(1, Int((refreshRate / preferred).rounded()))
    }

    /// Makes targets in the plan's format here, so the Render thread only swaps them in.
    public func apply(_ output: DisplayPlan.Output) {
        guard output.pixelFormat != format else { return }
        format = output.pixelFormat
        if let device { makeTargets(output.pixelFormat, device: device) }
    }

    /// Blocks until the GPU finished every committed frame and Metal ran its feedback handler, so no Metal thread is
    /// still working on them. Returns `false` on timeout. Not for the Render thread; call after the last `render`
    /// returned.
    @discardableResult
    public func waitUntilIdle(timeoutMilliseconds: UInt64 = 1000) -> Bool {
        idle.wait(for: committed, timeoutMilliseconds: timeoutMilliseconds)
    }

    // MARK: Virtual vsync (Render thread)

    private func fire() {
        guard let client else { return }
        guard onGrid else { return fireForFirstFrame(client) }
        // Ticks on the refresh grid, so timestamps do not carry the timer's wakeup jitter; a late wakeup skips refreshes
        // as a display would.
        let now = Self.now()
        let tick = max((max(now, startNanoseconds) - startNanoseconds) / intervalNanoseconds, lastTick + 1)
        lastTick = tick
        let targetNanoseconds = startNanoseconds + tick * intervalNanoseconds
        statistics.vsyncs.wrappingAdd(1, ordering: .relaxed)
        client.vsync(VSyncTiming(
            targetTime: HostTime(nanoseconds: targetNanoseconds),
            presentationTime: HostTime(nanoseconds: targetNanoseconds + intervalNanoseconds),
            interval: Int64(intervalNanoseconds),
            headroom: target.headroom
        ))
    }

    private func fireForFirstFrame(_ client: any PresenterClient) {
        let targetNanoseconds = Self.now() + intervalNanoseconds
        statistics.vsyncs.wrappingAdd(1, ordering: .relaxed)
        client.vsync(VSyncTiming(
            targetTime: HostTime(nanoseconds: targetNanoseconds),
            presentationTime: HostTime(nanoseconds: targetNanoseconds + intervalNanoseconds),
            interval: Int64(intervalNanoseconds),
            headroom: target.headroom
        ))
        // A frame is committed: the grid paces the rest, unless the client stopped vsync.
        guard committed > 0, timer != nil else { return }
        stopVSync()
        startVSync()
    }

    private static func now() -> UInt64 {
        HostTime(machAbsoluteTime: mach_absolute_time()).nanoseconds
    }

    // MARK: MetalPresenter

    /// Control plane. Makes targets once a format is known.
    func prepare(device: any MTLDevice) throws(MetalError) -> any MTLResidencySet {
        if let residency { return residency }
        let residency = try SurfaceTexture.makeResidencySet(device: device, label: "Flow offscreen presenter")
        self.device = device
        self.residency = residency
        if let format { makeTargets(format, device: device) }
        return residency
    }

    func currentDestination() -> RenderDestination? {
        if let made = posted.take() { swapIn(made) }
        guard let targets else { return nil }
        if !retired.isEmpty, completed.value.load(ordering: .acquiring) >= retiredAfter, let residency {
            for old in retired {
                for texture in old.textures { residency.removeAllocation(texture) }
            }
            residency.commit()
            retired.removeAll(keepingCapacity: true)
        }
        return RenderDestination(texture: targets.textures[nextBuffer], drawable: nil)
    }

    func willCommit(_: RenderDestination, frame: VideoFrame, at time: HostTime) {
        // Capacity exceeds the in-flight limit, so this only fails if completions stop arriving.
        _ = pending.push(Pending(pts: frame.pts, generation: frame.generation, expectedTime: time))
        committed += 1
        nextBuffer = (nextBuffer + 1) % Self.bufferCount
        statistics.framesCommitted.wrappingAdd(1, ordering: .relaxed)
    }

    /// Render thread, for tests: the target of the latest committed frame.
    var lastTarget: (any MTLTexture)? {
        guard committed > 0, let targets else { return nil }
        return targets.textures[(nextBuffer + Self.bufferCount - 1) % Self.bufferCount]
    }

    /// The IOSurface of the latest committed frame (opaque, as in `VideoThumbnail`), in `drawableFormat` and tagged by
    /// nothing: its color is the plan's `OutputColor`. For tools that read the picture back (Benchmarks/FormatMatrix);
    /// read only while nothing renders, e.g. paused once the frame's presentation was reported.
    public var lastSurface: AnyObject? { lastTarget?.iosurface }

    /// Control plane. Frames in flight keep drawing into the old targets until they complete.
    private func makeTargets(_ format: DisplayPixelFormat, device: any MTLDevice) {
        var made: [any MTLTexture] = []
        made.reserveCapacity(Self.bufferCount)
        do {
            for _ in 0..<Self.bufferCount {
                try made.append(SurfaceTexture.make(device: device, size: size, pixelFormat: format).texture)
            }
        } catch {
            FlowLog.render.failure(.error, "offscreen target allocation failed", error)
            return
        }
        posted.post(Targets(made))
    }

    /// Render thread.
    private func swapIn(_ made: Targets) {
        guard let residency else { return }
        for texture in made.textures { residency.addAllocation(texture) }
        residency.commit()
        if let targets {
            retired.append(targets)
            retiredAfter = committed
        }
        targets = made
        nextBuffer = 0
    }
}

/// Lets `waitUntilIdle` block on a semaphore the feedback handler signals once the awaited frame's handler is done,
/// rather than spinning while the GPU works.
private final class IdleWaiter: Sendable {
    /// Frames whose feedback handler finished.
    private let handled = Atomic<UInt64>(0)
    /// The `handled` count a waiter needs; 0 when none waits. Whoever clears it owns the one signal.
    private let target = Atomic<UInt64>(0)
    private let semaphore = DispatchSemaphore(value: 0)

    /// Feedback thread, last in the handler.
    func frameHandled() {
        let count = handled.add(1, ordering: .sequentiallyConsistent).newValue
        let wanted = target.load(ordering: .sequentiallyConsistent)
        guard wanted != 0, count >= wanted,
              target.compareExchange(expected: wanted, desired: 0, ordering: .sequentiallyConsistent).exchanged else { return }
        semaphore.signal()
    }

    /// One waiter at a time.
    func wait(for frames: UInt64, timeoutMilliseconds: UInt64) -> Bool {
        guard handled.load(ordering: .sequentiallyConsistent) < frames else { return true }
        target.store(frames, ordering: .sequentiallyConsistent)
        if handled.load(ordering: .sequentiallyConsistent) < frames,
           semaphore.wait(timeout: .now() + .milliseconds(Int(timeoutMilliseconds))) == .success {
            return true
        }
        // Reached before the wait, or timed out: withdraw. If the handler cleared the target first, take its signal.
        if target.compareExchange(expected: frames, desired: 0, ordering: .sequentiallyConsistent).exchanged {
            return handled.load(ordering: .sequentiallyConsistent) >= frames
        }
        semaphore.wait()
        return true
    }
}
