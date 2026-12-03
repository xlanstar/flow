import AppKit
import SwiftUI

/// How the measured window is built; each option reproduces part of FlowMac's player window.
struct WindowStyle {
    /// `--chromeless`: video under a transparent title bar (`fullSizeContentView`), as FlowMac's window.
    var chromeless = false
    /// `--no-buttons`: window buttons at alpha 0, as FlowMac while its controls are hidden.
    var buttons = true
    /// `--hide-titlebar`: the title bar container (`NSTitlebarContainerView`) over the video hidden.
    var titlebarHidden = false
    /// `--swiftui`: the video in an `NSViewRepresentable` inside an `NSHostingView` on black.
    var swiftUI = false
    /// `--material`: the video over a window-wide `NSVisualEffectView`, as SwiftUI windows have.
    var material = false
    /// `--transparent`: a non-opaque window with a clear background.
    var transparent = false
}

@MainActor
enum Windows {
    /// A black window over the whole screen, behind the measured window, isolates it from other screen updates.
    static func backdrop() -> NSWindow {
        let screen = NSScreen.main ?? NSScreen.screens[0]
        let backdrop = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        backdrop.backgroundColor = .black
        backdrop.isReleasedWhenClosed = false
        backdrop.orderFront(nil)
        return backdrop
    }

    /// A window of `size` points, 40 points below the menu bar at the screen's left edge.
    static func make(size: CGSize, style: WindowStyle) -> NSWindow {
        let screen = NSScreen.main ?? NSScreen.screens[0]
        var mask: NSWindow.StyleMask = [.titled, .resizable, .miniaturizable, .closable]
        if style.chromeless { mask.insert(.fullSizeContentView) }
        let window = NSWindow(
            contentRect: CGRect(origin: CGPoint(x: screen.frame.minX, y: screen.visibleFrame.maxY - size.height - 40), size: size),
            styleMask: mask,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.title = "Compositing probe"
        if style.chromeless {
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
        }
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(type)?.alphaValue = style.buttons ? 1 : 0
        }
        if style.titlebarHidden {
            window.standardWindowButton(.closeButton)?.superview?.superview?.isHidden = true
        }
        if style.transparent {
            window.isOpaque = false
            window.backgroundColor = .clear
        }
        return window
    }

    /// Puts `video` into `window` as `style` asks.
    static func install(_ video: NSView, in window: NSWindow, style: WindowStyle) {
        let size = window.contentLayoutRect.size
        video.autoresizingMask = [.width, .height]
        if style.swiftUI {
            let hosting = NSHostingView(rootView: HostedVideo(view: video))
            hosting.frame = CGRect(origin: .zero, size: size)
            window.contentView = hosting
        } else if style.material {
            let background = NSVisualEffectView(frame: CGRect(origin: .zero, size: size))
            background.material = .windowBackground
            background.blendingMode = .behindWindow
            background.state = .followsWindowActiveState
            window.contentView = background
            video.frame = background.bounds
            background.addSubview(video)
        } else {
            video.frame = CGRect(origin: .zero, size: size)
            window.contentView = video
        }
    }
}

/// The video view in SwiftUI, as `PlayerView` hosts it.
struct HostedVideo: View {
    let view: NSView

    var body: some View {
        ZStack(alignment: .bottom) {
            VideoRepresentable(view: view).ignoresSafeArea()
        }
        .background(.black)
    }
}

private struct VideoRepresentable: NSViewRepresentable {
    let view: NSView

    func makeNSView(context _: Context) -> NSView {
        let host = NSView()
        view.frame = host.bounds
        view.autoresizingMask = [.width, .height]
        host.addSubview(view)
        return host
    }

    func updateNSView(_: NSView, context _: Context) {}
}
