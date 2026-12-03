import AppKit
import FlowDiagnostics

/// Finder "Open With", `flow://open` links, and orderly engine shutdown on quit.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let app = AppModel()

    func application(_: NSApplication, open urls: [URL]) {
        FlowSignpost.eventControl(FlowSignpost.open)
        app.open(urls)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Shutdown unloads the media, which would show the empty player over the video until exit. Transparent rather
        // than ordered out: window restoration keeps the windows open at quit.
        for window in sender.windows {
            window.alphaValue = 0
            window.ignoresMouseEvents = true
        }
        // Engine threads and audio output stop before exit (PlayerSession requires `shutdown()`).
        Task {
            await app.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
