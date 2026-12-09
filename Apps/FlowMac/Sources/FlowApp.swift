import FlowComposition
import FlowUI
import SwiftUI

/// Flow for macOS: one player window; opening a file replaces its media.
@main
struct FlowApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    init() {
        AppModel.activateModules()
    }

    var body: some Scene {
        // A single `Window`: one engine and one Metal/audio stack for the app's lifetime (Minimal player).
        // The app name, not translated.
        Window(Text(verbatim: "Flow"), id: "player") {
            PlayerWindow(app: delegate.app)
        }
        // Video fills the window under the traffic lights, so the content size is exactly the video's aspect ratio.
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 960, height: 540)
        .windowResizability(.contentMinSize)
        .commands {
            AppCommands(app: delegate.app)
            PlayerCommands(player: delegate.app.api, moduleViews: delegate.app.player?.moduleViews)
        }
        AboutWindow()
        // Flow › Settings… (⌘,): an editor of settings.json.
        Settings {
            if let player = delegate.app.player, let settings = player.settings {
                SettingsView(
                    settings: settings,
                    player: player.api,
                    moduleViews: player.moduleViews,
                    moduleInstall: delegate.app.moduleInstall,
                    restart: delegate.app.restart
                )
            }
        }
        .defaultSize(PlayerDesign.settingsWindowDefaultSize)
    }
}
