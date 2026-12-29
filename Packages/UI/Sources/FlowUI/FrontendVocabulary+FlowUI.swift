public import FlowPlayerAPI

// The app's own properties: the core never reads them, so they are registered by the app, not built in
// (docs/properties.md#design).

extension FrontendVocabulary {
    /// What FlowUI's views and the app use; pass it to the player the app assembles.
    public static let flowUI = FrontendVocabulary(
        properties: [
            PropertyDescriptor(
                .windowFullScreen,
                default: false,
                summary: "Full screen; the app applies it to its window and reports the actual state."
            ),
            PropertyDescriptor(
                .windowKeepAspect,
                default: false,
                savable: true,
                summary: "Locks the window to the video's aspect ratio; video.rotate then resizes it. Off, the picture is letterboxed."
            ),
            PropertyDescriptor(
                .windowStatistics,
                default: false,
                savable: true,
                summary: "Statistics overlay: implementations, formats, frames, and GPU time; the app draws it from statistics."
            ),
            PropertyDescriptor(.mcpEnabled, default: false, savable: true, summary: "MCP server on 127.0.0.1:mcp.port; the app applies it."),
            PropertyDescriptor(.mcpPort, default: 17_996, savable: true, summary: "MCP server port, 1...65535.") {
                (1...65_535).contains($0) ? $0 : nil
            },
        ],
        // docs/getting-started.md#keyboard-shortcuts.
        bindings: [
            InputBinding(KeyChord("f"), InputCommand("cycle", [PropertyKey<Bool>.windowFullScreen.name])),
            InputBinding(KeyChord("i"), InputCommand("cycle", [PropertyKey<Bool>.windowStatistics.name])),
            InputBinding(KeyChord("LEFT", meta: true), InputCommand(CommandKey<Void>.playlistPrev.name)),
            InputBinding(KeyChord("RIGHT", meta: true), InputCommand(CommandKey<Void>.playlistNext.name)),
        ]
    )
}

extension PropertyKey where Value == Bool {
    /// mpv `fullscreen`.
    public static var windowFullScreen: Self { Self("window.fullscreen") }
    /// mpv `keepaspect-window`; the app applies it to its window.
    public static var windowKeepAspect: Self { Self("window.keep-aspect") }
    /// Shows the statistics OSD (mpv `stats`), which reads `PlayerAPI.statistics` only while shown.
    public static var windowStatistics: Self { Self("window.statistics") }
    /// The app's MCP server (docs/mcp.md#enable).
    public static var mcpEnabled: Self { Self("mcp.enabled") }
}

extension PropertyKey where Value == Int {
    public static var mcpPort: Self { Self("mcp.port") }
}

extension CommandKey where Arguments == Void {
    /// mpv `playlist-prev`: the previous media file in the folder of `playback.path`; the app registers it with
    /// `VocabularyRegistry.registerFolderPlaylist(player:open:)`.
    public static var playlistPrev: Self { Self("playlist-prev") }
    /// mpv `playlist-next`: the next media file in the folder of `playback.path`.
    public static var playlistNext: Self { Self("playlist-next") }
}
