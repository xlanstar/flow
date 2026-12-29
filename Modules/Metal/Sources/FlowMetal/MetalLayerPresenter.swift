import AppKit
import FlowMedia
import FlowModuleAPI
import Metal
import QuartzCore
import Synchronization

/// Creates `MetalLayerPresenter`s for `MetalVideoView` surfaces.
final class MetalLayerPresenterFactory: PresenterFactory {
    let id = "metal.layer"

    @MainActor
    func make(_ surface: PresentationSurface, client: any PresenterClient) throws -> any Presenter {
        guard let view = surface.object as? MetalVideoView else { throw MetalError.unsupportedSurface }
        let presenter = MetalLayerPresenter(layer: view.metalLayer, client: client)
        view.attach(presenter)
        return presenter
    }

    @MainActor
    func makeSurface() -> AnyObject? {
        MetalVideoView()
    }
}

/// Default presenter (docs/architecture/engine.md#presenter): a `CAMetalLayer` driven by `CAMetalDisplayLink` on the Render thread.
///
/// Thread ownership: layer configuration and target updates on the main thread; display link, drawable, and vsync on
/// the Render thread; `target` from any thread.
// @unchecked Sendable: each mutable member is confined to the thread named in its comment; `target` is behind a Mutex.
final class MetalLayerPresenter: MetalPresenter, @unchecked Sendable {
    private let layer: CAMetalLayer
    private let client: any PresenterClient
    private let presentations: PresentationLog
    private let presentedHandler: MTLDrawablePresentedHandler
    private let state: Mutex<DisplayTarget>
    /// `Double` bits of the screen's current EDR headroom, for `VSyncTiming.headroom`; written on the main thread.
    private let currentHeadroom = Atomic<UInt64>(1.0.bitPattern)
    /// Main thread. The applied output follows the headroom (`DisplayPlan.followsHeadroom`).
    private var followsHeadroom = false
    /// Main thread. `primeLayer` has presented the drawables whose presentation goes unreported.
    private(set) var isPrimed = false
    /// From `primeLayer` until its drawables are presented; the first-frame timer skips its vsyncs meanwhile, so no
    /// frame presents before them and is covered.
    private let priming = Atomic<Bool>(false)
    private let linkDelegate = DisplayLinkDelegate()

    // Render thread.
    /// Made once the first frame is drawn (`startFirstFrameTimer`).
    private var displayLink: CAMetalDisplayLink?
    /// Brings vsync until the first frame is drawn.
    private var firstFrameTimer: CFRunLoopTimer?
    /// `willCommit` ran since the timer's last vsync began.
    private var committed = false
    private var drawable: (any CAMetalDrawable)?
    private(set) var frameRateRange = CAFrameRateRange.default
    private var nominalInterval: CFTimeInterval = 1.0 / 60
    private var lastPresentationTimestamp: CFTimeInterval = 0

    @MainActor
    init(layer: CAMetalLayer, client: any PresenterClient) {
        layer.pixelFormat = .bgra8Unorm
        // The display pass is a compute kernel, which writes the drawable as a shader.
        layer.framebufferOnly = false
        // No `maximumDrawableCount`: `CAMetalDisplayLink` ignores it (docs/architecture/rendering.md#threads-and-components).
        layer.isOpaque = true
        layer.backgroundColor = CGColor.black
        layer.colorspace = CGColorSpace(name: CGColorSpace.itur_709)
        self.layer = layer
        self.client = client
        let presentations = PresentationLog(client: client)
        self.presentations = presentations
        presentedHandler = { drawable in
            presentations.presented(drawableID: drawable.drawableID, presentedTime: drawable.presentedTime)
        }
        let size = PixelSize(width: Int(layer.drawableSize.width), height: Int(layer.drawableSize.height))
        state = Mutex(DisplayTarget(size: size, scale: layer.contentsScale, refreshRateRange: 60...60, capability: .compositor))
        linkDelegate.presenter = self
    }

    deinit {
        displayLink?.invalidate()
        if let firstFrameTimer { CFRunLoopTimerInvalidate(firstFrameTimer) }
    }

    // MARK: Presenter

    var target: DisplayTarget { state.withLock { $0 } }

    func startVSync() {
        lastPresentationTimestamp = 0
        guard let displayLink else { return startFirstFrameTimer() }
        displayLink.isPaused = false
    }

    func stopVSync() {
        stopFirstFrameTimer()
        // Paused links neither call back nor wake the thread (PERF-04).
        displayLink?.isPaused = true
        drawable = nil
    }

    func setFrameRateRange(_ range: FrameRateRange) {
        frameRateRange = CAFrameRateRange(
            minimum: Float(range.minimum),
            maximum: Float(range.maximum),
            preferred: Float(range.preferred)
        )
        // The interval reported until two presentation timestamps give the real one.
        nominalInterval = 1 / range.preferred
        displayLink?.preferredFrameRateRange = frameRateRange
    }

    // MARK: Display link (Render thread)

    /// A drawable presented at once reaches the screen about this many refreshes later (27 ms at 120 Hz, M4 Max).
    static let immediatePresentationRefreshes = 3.0

    /// Until the first frame is drawn, vsync comes from a timer at the nominal interval, with a drawable from
    /// `nextDrawable` that presents at once: through `CAMetalDisplayLink` a drawable reaches the screen 4 refreshes after
    /// its update's deadline, 41 ms at 120 Hz (PERF-02, docs/architecture/rendering.md#threads-and-components). No drawable of the link
    /// is in flight yet, so `nextDrawable` does not wait.
    private func startFirstFrameTimer() {
        guard firstFrameTimer == nil else { return }
        let timer = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent(), nominalInterval, 0, 0) { [weak self] _ in
            self?.firstFrameTimerFired()
        }
        CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, .commonModes)
        firstFrameTimer = timer
    }

    private func stopFirstFrameTimer() {
        guard let firstFrameTimer else { return }
        CFRunLoopTimerInvalidate(firstFrameTimer)
        self.firstFrameTimer = nil
    }

    private func firstFrameTimerFired() {
        guard !priming.load(ordering: .acquiring), let next = layer.nextDrawable() else { return }
        drawable = next
        committed = false
        let now = CACurrentMediaTime()
        client.vsync(VSyncTiming(
            targetTime: HostTime(seconds: now + nominalInterval),
            presentationTime: HostTime(seconds: now + Self.immediatePresentationRefreshes * nominalInterval),
            interval: Int64(nominalInterval * 1e9),
            headroom: Double(bitPattern: currentHeadroom.load(ordering: .relaxed))
        ))
        // The client may stop vsync during the vsync, e.g. paused once the first frame is drawn (PERF-04).
        let stopped = firstFrameTimer == nil
        drawable = nil
        // A frame is drawn: the display link paces the rest, paused if vsync was stopped.
        guard committed else { return }
        stopFirstFrameTimer()
        let link = CAMetalDisplayLink(metalLayer: layer)
        link.delegate = linkDelegate
        link.preferredFrameRateRange = frameRateRange
        link.isPaused = stopped
        link.add(to: .current, forMode: .common)
        displayLink = link
    }

    fileprivate func displayLinkNeedsUpdate(_ update: CAMetalDisplayLink.Update) {
        drawable = update.drawable
        let presentation = update.targetPresentationTimestamp
        var interval = presentation - lastPresentationTimestamp
        if lastPresentationTimestamp == 0 || interval <= 0 || interval > 0.25 { interval = nominalInterval }
        lastPresentationTimestamp = presentation
        client.vsync(VSyncTiming(
            targetTime: HostTime(seconds: update.targetTimestamp),
            presentationTime: HostTime(seconds: presentation),
            interval: Int64(interval * 1e9),
            headroom: Double(bitPattern: currentHeadroom.load(ordering: .relaxed))
        ))
        // An unused drawable goes back to the layer.
        drawable = nil
    }

    // MARK: MetalPresenter

    /// Presentation is reported by the drawable's presented handler instead, so GPU time is sampled (`GPUTimingSampler`).
    var frameCompletion: FrameSubmitter.Completion? { nil }

    /// Main thread (the core connects on the main actor). Drawables come from `device`.
    func prepare(device: any MTLDevice) -> any MTLResidencySet {
        layer.device = device
        return layer.residencySet
    }

    func currentDestination() -> RenderDestination? {
        guard let drawable else { return nil }
        return RenderDestination(texture: drawable.texture, drawable: drawable)
    }

    func willCommit(_ destination: RenderDestination, frame: VideoFrame, at time: HostTime) {
        guard let drawable = destination.drawable else { return }
        presentations.record(drawableID: drawable.drawableID, frame: frame, expectedTime: time)
        drawable.addPresentedHandler(presentedHandler)
        // One drawable per vsync.
        self.drawable = nil
        committed = true
    }

    @MainActor
    func apply(_ output: DisplayPlan.Output) {
        // Only here, not as the view resizes: no drawable is of another size than the pipeline drawing it
        // (docs/architecture/rendering.md#how-window-size-affects-scaling).
        let size = CGSize(width: output.size.width, height: output.size.height)
        if layer.drawableSize != size { layer.drawableSize = size }
        // Plans whose color has no format fail in `DisplayProgram` and are never applied.
        layer.colorspace = (try? LayerFormat(output.color))?.colorSpace
        layer.pixelFormat = MTLPixelFormat(output.pixelFormat)
        // Set before EDR turns on, so the compositor never shows HDR untone-mapped.
        layer.edrMetadata = LayerFormat.edrMetadata(for: output.color)
        layer.toneMapMode = LayerFormat.toneMapMode(for: output.color)
        layer.wantsExtendedDynamicRangeContent = output.color.dynamicRange == .extended
        followsHeadroom = output.color.dynamicRange == .extended && output.color.toneMapping == .none
        updateContentsHeadroom()
    }

    /// The headroom the graph maps to, so the compositor needs no more; 0 (untagged) otherwise.
    @MainActor
    private func updateContentsHeadroom() {
        let headroom = followsHeadroom ? Double(bitPattern: currentHeadroom.load(ordering: .relaxed)) : 0
        if layer.contentsHeadroom != headroom { layer.contentsHeadroom = headroom }
    }

    // MARK: View (main thread)

    /// The first drawables a new `CAMetalLayer` presents, whose presented handlers report `presentedTime` 0 although
    /// they reach the screen (screen capture, M4 Max, macOS 27.2).
    static let unreportedFirstDrawables = 2

    /// Called by `MetalVideoView` once it is in a window: presents the drawables whose presentation goes unreported, so
    /// the first frame of a load is reported on screen (`frameDidPresent`) like the others
    /// (docs/architecture/rendering.md#threads-and-components). Only before a plan sets the drawable size and before the display
    /// link exists, so no pipeline draws a drawable of this size.
    /// `queue` presents them; tests pass a suspended one.
    @MainActor
    func primeLayer(pixelSize: CGSize, queue: DispatchQueue = .global(qos: .userInitiated)) {
        guard !isPrimed, layer.device != nil, layer.drawableSize == .zero, pixelSize.width > 0, pixelSize.height > 0 else { return }
        isPrimed = true
        layer.drawableSize = pixelSize
        priming.store(true, ordering: .releasing)
        // Off the main thread: taking a drawable can wait for the previous one (about 8 ms), while the window is made.
        queue.async { [self] in
            // New drawables are zero-filled: black in the layer's initial `bgra8Unorm`, like the window behind the video.
            for _ in 0..<Self.unreportedFirstDrawables {
                layer.nextDrawable()?.present()
            }
            priming.store(false, ordering: .releasing)
        }
    }

    /// Called by `MetalVideoView` when its size, scale, or screen changes.
    @MainActor
    func viewGeometryDidChange(pixelSize: CGSize, scale: Double, screen: NSScreen?) {
        let refreshRates = Self.refreshRates(of: screen)
        // Potential in the target, so moving with brightness never recompiles; the current one goes with each vsync.
        let headroom = Double(screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1)
        viewGeometryDidChange(
            pixelSize: pixelSize,
            scale: scale,
            refreshRates: refreshRates,
            headroom: headroom,
            currentHeadroom: Double(screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1)
        )
    }

    @MainActor
    func viewGeometryDidChange(
        pixelSize: CGSize,
        scale: Double,
        refreshRates: ClosedRange<Double>,
        headroom: Double = 1,
        currentHeadroom: Double = 1
    ) {
        // NSScreen posts `didChangeScreenParametersNotification` when the current headroom changes.
        let current = min(max(currentHeadroom, 1), max(headroom, 1))
        let headroomChanged = self.currentHeadroom.exchange(current.bitPattern, ordering: .relaxed) != current.bitPattern
        if headroomChanged { updateContentsHeadroom() }
        if layer.contentsScale != scale { layer.contentsScale = scale }
        // The graph maps to the current headroom, so a paused picture is drawn again for it.
        update(notifying: headroomChanged && followsHeadroom) {
            $0.size = PixelSize(width: Int(pixelSize.width), height: Int(pixelSize.height))
            $0.scale = scale
            $0.refreshRateRange = refreshRates
            $0.headroom = max(headroom, 1)
        }
    }

    /// Rates the screen can switch to (ProMotion／VRR); its top rate alone without refresh intervals, 60 Hz without a
    /// screen.
    @MainActor
    static func refreshRates(of screen: NSScreen?) -> ClosedRange<Double> {
        let top = Double(screen?.maximumFramesPerSecond ?? 60)
        guard let screen, screen.minimumRefreshInterval > 0, screen.maximumRefreshInterval >= screen.minimumRefreshInterval else {
            return top...top
        }
        return (1 / screen.maximumRefreshInterval)...(1 / screen.minimumRefreshInterval)
    }

    /// Applies `change` and notifies the core if the target changed, or anyway with `notifying`.
    private func update(notifying: Bool = false, _ change: (inout DisplayTarget) -> Void) {
        let changed = state.withLock { target in
            let old = target
            change(&target)
            return target != old
        }
        if changed || notifying { client.displayTargetDidChange() }
    }
}

/// `CAMetalDisplayLink` holds its delegate weakly and requires an `NSObject`.
// @unchecked Sendable: `presenter` is set once on the main thread before the link exists.
private final class DisplayLinkDelegate: NSObject, CAMetalDisplayLinkDelegate, @unchecked Sendable {
    weak var presenter: MetalLayerPresenter?

    func metalDisplayLink(_: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        presenter?.displayLinkNeedsUpdate(update)
    }
}
