public import SwiftUI

/// The player window while no media is open (UI-08): Open…, Open URL…, the file played last, and the others by day.
///
/// FlowUI does not read the playback history; the app passes the files and acts on them. Give it to `PlayerView` as
/// its placeholder:
///
/// ```swift
/// PlayerView(model: model) { VideoSurface(…) } placeholder: {
///     WelcomeView(
///         recentFiles: files, open: app.open, showOpenPanel: app.showOpenPanel, showOpenURL: app.showOpenURL,
///         remove: app.forget, clear: app.forgetAll
///     )
/// }
/// ```
public struct WelcomeView: View {
    private let recentFiles: [RecentFile]
    private let open: (RecentFile) -> Void
    private let showOpenPanel: () -> Void
    private let showOpenURL: () -> Void
    private let remove: (RecentFile) -> Void
    private let clear: () -> Void

    /// - Parameters:
    ///   - recentFiles: Newest first.
    ///   - open: Opens a file where it stopped: a click on the latest, Return, or a double-click.
    ///   - showOpenURL: Asks for a URL to play (`OpenURLView`).
    ///   - remove: Forgets a file.
    ///   - clear: Forgets every file, once confirmed.
    public init(
        recentFiles: [RecentFile],
        open: @escaping (RecentFile) -> Void,
        showOpenPanel: @escaping () -> Void,
        showOpenURL: @escaping () -> Void,
        remove: @escaping (RecentFile) -> Void,
        clear: @escaping () -> Void
    ) {
        self.recentFiles = recentFiles
        self.open = open
        self.showOpenPanel = showOpenPanel
        self.showOpenURL = showOpenURL
        self.remove = remove
        self.clear = clear
    }

    public var body: some View {
        // One layout at every width: nothing follows the window's size, so resizing does not rebuild the body.
        Group {
            if recentFiles.isEmpty {
                WelcomeIntro(isCompact: false, showOpenPanel: showOpenPanel, showOpenURL: showOpenURL)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 16) {
                    WelcomeIntro(isCompact: true, showOpenPanel: showOpenPanel, showOpenURL: showOpenURL)
                        .padding([.horizontal, .top])
                    RecentFilesList(files: recentFiles, open: open, remove: remove, clear: clear)
                }
                // Long rows are hard to follow from name to status.
                .frame(maxWidth: PlayerDesign.welcomeMaxWidth)
                .frame(maxWidth: .infinity)
            }
        }
        .background {
            // Empty space moves the window, as the video does.
            Color.clear
                .contentShape(.rect)
                .gesture(WindowDragGesture())
        }
    }
}
