public import FlowMedia

/// Opaque handle to where video is shown, supplied by the app (e.g. a `CAMetalLayer`).
/// Presenter factories cast `object` to the type they support.
public struct PresentationSurface {
    public let object: AnyObject

    public init(_ object: AnyObject) {
        self.object = object
    }
}

public protocol PresenterFactory: Sendable {
    var id: String { get }
    /// Control plane. Throw if `surface` is not a type this factory handles.
    /// - Parameter client: Receives every callback for the presenter's lifetime; keep it strongly.
    @MainActor func make(_ surface: PresentationSurface, client: any PresenterClient) throws -> any Presenter
    /// Control plane. A new platform view (e.g. `NSView`) that `make` accepts as `PresentationSurface(view)`,
    /// so the app needs no presenter types; `nil` (the default) if the factory takes only app-supplied surfaces.
    @MainActor func makeSurface() -> AnyObject?
}

@MainActor
extension PresenterFactory {
    public func makeSurface() -> AnyObject? { nil }
}

/// Drawable pixel format of the display target.
public enum DisplayPixelFormat: String, Sendable, Hashable, CaseIterable {
    case bgra8Unorm
    /// 10-bit for the compositor's tone mapping, which takes BGR order slowly (docs/architecture/rendering.md#output-color).
    case rgb10a2Unorm
    /// 10-bit the display scans out directly in full screen (docs/architecture/rendering.md#output-color).
    case bgr10a2Unorm
    case rgba16Float

    public var bytesPerPixel: Int {
        switch self {
        case .bgra8Unorm, .rgb10a2Unorm, .bgr10a2Unorm: 4
        case .rgba16Float: 8
        }
    }

    /// Bits per color channel of a fixed-point format; `nil` for floating point.
    public var fixedPointBitDepth: Int? {
        switch self {
        case .bgra8Unorm: 8
        case .rgb10a2Unorm, .bgr10a2Unorm: 10
        case .rgba16Float: nil
        }
    }
}

/// What the video is drawn into (docs/architecture/engine.md#presenter).
///
/// Describes the display only; the drawable format and color come from `DisplayPlan.Output`.
public struct DisplayTarget: Sendable, Equatable {
    /// Drawable size in pixels.
    public var size: PixelSize
    /// Pixels per point of the drawable (Retina 2); 1 where there are no points (offscreen).
    public var scale: Double
    /// Refresh rates in Hz the display can switch to (ProMotion / VRR); equal bounds for a fixed-rate display.
    public var refreshRateRange: ClosedRange<Double>
    /// Most EDR headroom the display can reach (peak over SDR white); 1 for SDR displays. The current one is in
    /// `VSyncTiming.headroom`.
    public var headroom: Double
    /// What the presenter can show; the Display Graph picks the drawable format and color from it.
    public var capability: OutputCapability

    public init(
        size: PixelSize,
        scale: Double = 1,
        refreshRateRange: ClosedRange<Double>,
        headroom: Double = 1,
        capability: OutputCapability = .compositor
    ) {
        self.size = size
        self.scale = scale
        self.refreshRateRange = refreshRateRange
        self.headroom = headroom
        self.capability = capability
    }
}

/// Primaries and transfer function a drawable can be tagged with.
public struct OutputColorSpace: Sendable, Equatable {
    public var primaries: ColorPrimaries
    public var transfer: TransferCharacteristics

    public init(_ primaries: ColorPrimaries, _ transfer: TransferCharacteristics) {
        self.primaries = primaries
        self.transfer = transfer
    }

    /// What CoreGraphics and CoreVideo name on macOS: BT.709, BT.2020, and Display P3 with the BT.709, sRGB, PQ, or HLG
    /// curve; SMPTE C and BT.470BG with the BT.709 curve. Each has `ColorPrimaries.chromaticities`.
    public static let standard: [Self] = {
        var spaces: [Self] = []
        for primaries in [ColorPrimaries.bt709, .bt2020, .smpte432] {
            for transfer in [TransferCharacteristics.bt709, .srgb, .smpte2084, .aribStdB67] {
                spaces.append(Self(primaries, transfer))
            }
        }
        return spaces + [Self(.smpte170m, .bt709), Self(.bt470bg, .bt709)]
    }()

    /// Extended-range linear Display P3 (`rgba16Float`, 1 = SDR white): EDR without the compositor's tone mapping.
    public static let extendedLinearP3 = Self(.smpte432, .linear)
}

/// What a presenter can hand to the compositor (docs/architecture/rendering.md#output-color); the Display Graph picks the
/// drawable format, color, and who tone maps from it.
public struct OutputCapability: Sendable, Equatable {
    /// Colors the drawable can be tagged with, which the compositor converts to the display; the Display Graph
    /// approximates any other to one of them. A `.linear` transfer is extended-range light, 1 = SDR white.
    public var colorSpaces: [OutputColorSpace]
    /// Drawable formats it shows.
    public var pixelFormats: [DisplayPixelFormat]
    /// The compositor tone maps tagged PQ and HLG to the display's current headroom (`ToneMapping.compositor`).
    public var toneMapsHDR: Bool

    public init(colorSpaces: [OutputColorSpace], pixelFormats: [DisplayPixelFormat], toneMapsHDR: Bool) {
        self.colorSpaces = colorSpaces
        self.pixelFormats = pixelFormats
        self.toneMapsHDR = toneMapsHDR
    }

    /// A macOS compositor (e.g. `CAMetalLayer`): every standard color space and extended-range linear Display P3, tone
    /// mapping PQ and HLG.
    public static let compositor = Self(
        colorSpaces: OutputColorSpace.standard + [.extendedLinearP3],
        pixelFormats: [.bgra8Unorm, .rgb10a2Unorm, .bgr10a2Unorm, .rgba16Float],
        toneMapsHDR: true
    )

    /// SDR only (e.g. a seek bar thumbnail): 8-bit, with HDR mapped to SDR white by the graph.
    public static let sdr = Self(
        colorSpaces: OutputColorSpace.standard.filter { !$0.transfer.isHDR },
        pixelFormats: [.bgra8Unorm],
        toneMapsHDR: false
    )

    /// Whether the drawable can be tagged with `primaries` and `transfer`.
    public func canTag(_ primaries: ColorPrimaries, _ transfer: TransferCharacteristics) -> Bool {
        colorSpaces.contains(OutputColorSpace(primaries, transfer))
    }

    /// Whether the compositor can take `transfer` (PQ or HLG) and tone map it.
    public func toneMaps(_ transfer: TransferCharacteristics) -> Bool {
        toneMapsHDR && transfer.isHDR && colorSpaces.contains { $0.transfer == transfer }
    }

    /// Whether it shows extended-range linear Display P3, for the graph's tone mapping to the headroom.
    public var showsExtendedLinear: Bool {
        pixelFormats.contains(.rgba16Float) && colorSpaces.contains(.extendedLinearP3)
    }
}

/// Refresh rates in Hz for the display to run at, chosen by the core (docs/architecture/engine.md#clock-and-av-sync).
public struct FrameRateRange: Sendable, Equatable {
    public var minimum: Double
    public var maximum: Double
    public var preferred: Double

    public init(minimum: Double, maximum: Double, preferred: Double) {
        self.minimum = minimum
        self.maximum = maximum
        self.preferred = preferred
    }
}

/// Shows rendered frames and drives the Render thread with vsync callbacks.
///
/// The core creates the Render thread (a run loop thread) and calls `startVSync`/`stopVSync`/`setFrameRateRange` on it;
/// attach the display link to `RunLoop.current` in the default or common mode so callbacks land on that thread.
public protocol Presenter: AnyObject {
    /// Any thread. Current target; call `PresenterClient.displayTargetDidChange()` when it changes.
    var target: DisplayTarget { get }
    /// Render thread. Calls `client.vsync` once per refresh on this thread until `stopVSync`.
    func startVSync()
    /// Render thread, possibly from inside `vsync`. No further vsync callbacks or wakeups (PERF-04);
    /// the last frame stays on screen.
    func stopVSync()
    /// Render thread. Refresh rates to run vsync at, chosen by the core from the content frame rate and
    /// `target.refreshRateRange`; apply as given (e.g. `CAMetalDisplayLink.preferredFrameRateRange`). Called before
    /// the first `startVSync` and again whenever the choice changes.
    func setFrameRateRange(_ range: FrameRateRange)
    /// Main actor, once per new plan: after its pipeline is built and before it renders. Applies the plan's
    /// drawable size, format, and color (docs/architecture/rendering.md#output-color); must not change `target`. Drawables
    /// follow only this, not the view: a pipeline skips one of another size or format.
    @MainActor func apply(_ output: DisplayPlan.Output)
}

/// Implemented by the core; receives `Presenter` callbacks.
public protocol PresenterClient: AnyObject, Sendable {
    /// Render thread, once per vsync while started. Selects a frame and calls `DisplayPipeline.render` at most once.
    func vsync(_ timing: VSyncTiming)
    /// Any thread. `Presenter.target` changed, or the current headroom (`VSyncTiming.headroom`) while vsync may be
    /// stopped; the core recompiles the Display Graph, and draws again if the plan follows the headroom.
    func displayTargetDidChange()
    /// Any thread except Audio render. A rendered frame reached the screen.
    func frameDidPresent(_ frame: PresentedFrame)
}

/// One display refresh.
public struct VSyncTiming: Sendable, Equatable {
    /// Deadline for submitting GPU work (`CAMetalDisplayLink.Update.targetTimestamp`).
    public var targetTime: HostTime
    /// When the drawable will be on screen (`targetPresentationTimestamp`).
    public var presentationTime: HostTime
    /// Refresh interval in nanoseconds.
    public var interval: Int64
    /// The display's current EDR headroom (peak over SDR white), which follows brightness; 1 for SDR. At most
    /// `DisplayTarget.headroom`. A per-frame value, e.g. for the graph's tone mapping: changes never recompile.
    public var headroom: Double

    public init(targetTime: HostTime, presentationTime: HostTime, interval: Int64, headroom: Double = 1) {
        self.targetTime = targetTime
        self.presentationTime = presentationTime
        self.interval = interval
        self.headroom = headroom
    }
}

/// Actual display time of a rendered frame.
public struct PresentedFrame: Sendable, Equatable {
    public var pts: MediaTime
    public var generation: UInt32
    /// The `time` passed to `DisplayPipeline.render`.
    public var expectedTime: HostTime
    /// When it actually appeared (`MTLDrawable.presentedTime`).
    public var presentedTime: HostTime

    public init(pts: MediaTime, generation: UInt32, expectedTime: HostTime, presentedTime: HostTime) {
        self.pts = pts
        self.generation = generation
        self.expectedTime = expectedTime
        self.presentedTime = presentedTime
    }
}
