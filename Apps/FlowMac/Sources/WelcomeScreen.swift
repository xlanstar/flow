import FlowUI
import SwiftUI

/// The player's placeholder: the welcome window with the files played last.
///
/// Its own view so that only it reads `showsWelcome` and `recentFiles`: read in `PlayerScreen`, every file opening would
/// run `PlayerView`'s body again.
struct WelcomeScreen: View {
    let app: AppModel

    var body: some View {
        // Not while files from Finder or `flow` open at launch, nor while any opens: only the video's black shows.
        if app.showsWelcome {
            WelcomeView(
                recentFiles: app.recentFiles,
                open: app.open,
                showOpenPanel: app.showOpenPanel,
                showOpenURL: app.showOpenURL,
                remove: app.forget,
                clear: app.forgetAll
            )
            .task { await app.reloadRecentFiles() }
        }
    }
}
