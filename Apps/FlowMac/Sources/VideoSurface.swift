import FlowUI
import SwiftUI

/// The engine's video view inside SwiftUI; the player attached it at launch.
struct VideoSurface: NSViewRepresentable {
    let app: AppModel

    func makeNSView(context _: Context) -> VideoHostView {
        let host = VideoHostView(videoView: app.videoView)
        let window = app.window
        host.windowDidChange = { window.attach($0) }
        host.doubleClicked = { [weak app] in app?.playerModel?.toggleFullScreen() }
        host.rightClicked = { [weak app] in
            guard let model = app?.playerModel else { return }
            model.togglePause()
            model.noteActivity()
        }
        return host
    }

    func updateNSView(_: VideoHostView, context _: Context) {}
}
