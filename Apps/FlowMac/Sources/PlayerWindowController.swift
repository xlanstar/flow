import AppKit
import FlowMedia
import FlowUI
import QuartzCore

/// Window operations SwiftUI does not cover: fit to the video, aspect lock (`window.keep-aspect`), full screen state, window
/// button fade.
@MainActor
final class PlayerWindowController: NSObject {
    /// Called with the actual full screen state after each transition, including the green button.
    var fullScreenDidChange: ((Bool) -> Void)?
    private weak var window: NSWindow?
    private var buttonsVisible = true
    /// Video the window was last fitted to; `nil` while none is shown.
    private var fittedVideo: PixelSize?
    /// The last `window.fullscreen`.
    private var wantsFullScreen = false
    /// `window.keep-aspect`: the window keeps the video's aspect ratio and follows `video.rotate`. Off, the window keeps
    /// any size and the display pass letterboxes the picture. Turning it on shrinks the window to the picture.
    var keepsAspect = false {
        didSet {
            guard keepsAspect != oldValue else { return }
            applyAspectLock()
            guard keepsAspect, let window, let video = fittedVideo, !video.isEmpty, !isFullScreen else { return }
            let current = window.contentRect(forFrameRect: window.frame).size
            let content = VideoWindowSizing.contentSize(for: video, maximum: current, minimum: window.contentMinSize, upscales: true)
            setContentSize(content, animated: true)
        }
    }

    /// Fraction of the screen's visible area a new video may fill.
    private static let screenFraction = 0.85

    func attach(_ newWindow: NSWindow?) {
        guard newWindow !== window else { return }
        let center = NotificationCenter.default
        if let window {
            center.removeObserver(self, name: NSWindow.didEnterFullScreenNotification, object: window)
            center.removeObserver(self, name: NSWindow.didExitFullScreenNotification, object: window)
        }
        window = newWindow
        guard let newWindow else { return }
        center.addObserver(self, selector: #selector(fullScreenChanged), name: NSWindow.didEnterFullScreenNotification, object: newWindow)
        center.addObserver(self, selector: #selector(fullScreenChanged), name: NSWindow.didExitFullScreenNotification, object: newWindow)
        applyButtonVisibility(animated: false)
        applyAspectLock()
        guard wantsFullScreen else { return }
        // Next turn of the run loop: the window is not on screen yet while SwiftUI attaches its views.
        Task { [weak self] in
            guard let self, wantsFullScreen else { return }
            setFullScreen(true)
        }
    }

    /// Fades the close, minimize, and zoom buttons with the player's header.
    func setButtonsVisible(_ visible: Bool) {
        guard visible != buttonsVisible else { return }
        buttonsVisible = visible
        applyButtonVisibility(animated: true)
    }

    private var windowButtons: [NSButton] {
        [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { window?.standardWindowButton($0) }
    }

    private func applyButtonVisibility(animated: Bool) {
        // In full screen the buttons belong to the system's menu bar reveal; keep them shown there.
        let visible = buttonsVisible || isFullScreen
        let buttons = windowButtons
        guard animated else {
            for button in buttons {
                button.isHidden = !visible
                button.alphaValue = 1
            }
            return
        }
        if visible {
            for button in buttons where button.isHidden {
                button.alphaValue = 0
                button.isHidden = false
            }
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = PlayerDesign.fadeDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            for button in buttons {
                button.animator().alphaValue = visible ? 1 : 0
            }
        } completionHandler: { [weak self] in
            guard !visible else { return }
            // AppKit calls it on the main thread.
            MainActor.assumeIsolated { self?.hideFadedButtons() }
        }
    }

    // Faded buttons end hidden, not transparent: AppKit disables a window button at alpha 0, and with it Window ›
    // Minimize (⌘M) and File › Close (⌘W).
    private func hideFadedButtons() {
        // Shown again while fading.
        guard !buttonsVisible, !isFullScreen else { return }
        for button in windowButtons {
            button.isHidden = true
            button.alphaValue = 1
        }
    }

    var isFullScreen: Bool { window?.styleMask.contains(.fullScreen) ?? false }

    /// Applied to a window attached later too, e.g. when `flow --fullscreen` launches Flow.
    func setFullScreen(_ fullScreen: Bool) {
        wantsFullScreen = fullScreen
        guard let window, isFullScreen != fullScreen else { return }
        window.toggleFullScreen(nil)
    }

    /// Resizes the window to a newly loaded video's upright size; `nil` (no video) unlocks the aspect ratio. A change of
    /// the shown video's size (`video.rotate`) animates the window to the new aspect ratio with `keepsAspect`, and only
    /// moves the letterbox without.
    func fit(video: PixelSize?) {
        let previous = fittedVideo
        fittedVideo = video
        applyAspectLock()
        guard let window, let video, !video.isEmpty, previous == nil || keepsAspect, !isFullScreen, let screen = window.screen ?? NSScreen.main else { return }

        let visible = screen.visibleFrame
        let chrome = window.frameRect(forContentRect: .zero).size
        let maximum = CGSize(
            width: visible.width * Self.screenFraction - chrome.width,
            height: visible.height * Self.screenFraction - chrome.height
        )
        // SwiftUI's minimum includes the hidden title bar inset; growing to it keeps the aspect ratio exact.
        let content = VideoWindowSizing.contentSize(for: video, maximum: maximum, minimum: window.contentMinSize)
        setContentSize(content, animated: previous != nil)
    }

    private func applyAspectLock() {
        guard let window else { return }
        if keepsAspect, let video = fittedVideo, !video.isEmpty {
            window.contentAspectRatio = NSSize(width: video.width, height: video.height)
        } else {
            // Cancels `contentAspectRatio`.
            window.contentResizeIncrements = NSSize(width: 1, height: 1)
        }
    }

    /// Keeps the window's center, then pulls it back on screen.
    private func setContentSize(_ content: CGSize, animated: Bool) {
        guard let window, let screen = window.screen ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: content))
        frame.origin.x = window.frame.midX - frame.width / 2
        frame.origin.y = window.frame.midY - frame.height / 2
        frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        // Never `setFrame(_:display:animate: true)`: it blocks the main thread for the whole animation, and the call comes
        // from the engine's property update during a load, which would delay the first frame (PERF-02).
        if animated {
            window.animator().setFrame(frame, display: true)
        } else {
            window.setFrame(frame, display: true)
        }
    }

    @objc private func fullScreenChanged(_: Notification) {
        applyButtonVisibility(animated: false)
        fullScreenDidChange?(isFullScreen)
    }
}
