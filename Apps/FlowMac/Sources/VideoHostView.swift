import AppKit
import FlowDiagnostics

/// Hosts the engine's video view and reports the window it lands in.
/// Drags on the video move the window; double-clicks call `doubleClicked`.
final class VideoHostView: NSView {
    let videoView: NSView
    var windowDidChange: ((NSWindow?) -> Void)?
    var doubleClicked: (() -> Void)?

    init(videoView: NSView) {
        self.videoView = videoView
        super.init(frame: .zero)
        videoView.frame = bounds
        videoView.autoresizingMask = [.width, .height]
        addSubview(videoView)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // The video view itself has no interaction; its clicks come here.
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    // Moving the window here instead of by its background leaves drags on the SwiftUI controls to SwiftUI.
    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        if event.clickCount == 2 {
            doubleClicked?()
        } else if !window.styleMask.contains(.fullScreen) {
            window.performDrag(with: event)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { FlowSignpost.eventControl(FlowSignpost.window) }
        windowDidChange?(window)
    }
}
