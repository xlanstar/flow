import SwiftUI

/// Flow › About Flow with the licenses (PLAT-04), and File › Open… (⌘O) and Open URL… (⇧⌘O) in place of New.
struct AppCommands: Commands {
    let app: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About Flow") { openWindow(id: AboutWindow.id) }
        }
        CommandGroup(replacing: .newItem) {
            Button("Open…", action: app.showOpenPanel)
                .keyboardShortcut("o")
            Button("Open URL…", action: app.showOpenURL)
                .keyboardShortcut("o", modifiers: [.command, .shift])
        }
    }
}
