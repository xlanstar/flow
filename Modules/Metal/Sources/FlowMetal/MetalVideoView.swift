import AppKit
import FlowModuleAPI
import QuartzCore

/// Layer-backed view that shows video through a `CAMetalLayer`.
///
/// Wrap it in an `NSViewRepresentable` and hand `presentationSurface` to the engine:
///
/// ```swift
/// let view = MetalVideoView()
/// try await session.attach(view.presentationSurface)
/// ```
final class MetalVideoView: NSView {
    /// The backing layer; configured by the presenter.
    let metalLayer = CAMetalLayer()
    private weak var presenter: MetalLayerPresenter?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        // Contents come only from Metal; AppKit never redraws the layer.
        layerContentsRedrawPolicy = .never
        // Until the plan for a new size draws, Core Animation shows the last frame in the new bounds: scaled
        // proportionally, it keeps its aspect ratio (docs/architecture/rendering.md#how-window-size-affects-scaling).
        layerContentsPlacement = .scaleProportionallyToFit
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Pass to `PresenterFactory.make` (e.g. `PlayerSession.attach`).
    var presentationSurface: PresentationSurface { PresentationSurface(self) }

    override func makeBackingLayer() -> CALayer { metalLayer }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {}
    override var isOpaque: Bool { true }

    func attach(_ presenter: MetalLayerPresenter) {
        self.presenter = presenter
        geometryDidChange()
    }

    override func layout() {
        super.layout()
        geometryDidChange()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        geometryDidChange()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        geometryDidChange()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didChangeScreenNotification, object: window)
        center.removeObserver(self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(screenDidChange), name: NSWindow.didChangeScreenNotification, object: window)
            center.addObserver(self, selector: #selector(screenDidChange), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        }
        geometryDidChange()
    }

    @objc private func screenDidChange(_: Notification) {
        geometryDidChange()
    }

    /// Pushes the view size in pixels, Retina scale, and the screen's refresh rates and EDR headroom to the presenter.
    private func geometryDidChange() {
        guard let presenter else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
        let pixels = convertToBacking(bounds).size
        let size = CGSize(width: pixels.width.rounded(), height: pixels.height.rounded())
        presenter.viewGeometryDidChange(pixelSize: size, scale: scale, screen: window?.screen)
        if window != nil { presenter.primeLayer(pixelSize: size) }
    }
}
