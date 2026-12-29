import AppKit
import FlowCLI
import FlowComposition
import FlowDiagnostics
import FlowLibrary
import FlowMCP
import FlowMedia
import FlowPlayerAPI
import FlowSettingsAPI
import FlowUI
import Observation
import os

/// Owns the window's player and routes file opening to it.
@MainActor
@Observable
final class AppModel {
    let player: FlowPlayer?
    let playerModel: PlayerModel?
    /// `settings.json`; `nil` without a player.
    let settings: (any UserSettings)?
    /// Installs third-party modules in the settings window; `nil` without a player.
    let moduleInstall: ModuleInstallModel?
    /// Crashes of past runs to tell the user about; `nil` without a player.
    let crashes: CrashNoticeModel?
    /// Set when the modules cannot start, e.g. without a Metal 4 GPU.
    let startupError: String?
    var isImporterPresented = false
    /// File › Open URL… and the welcome window's sheet.
    var isOpenURLPresented = false
    /// `applicationDidFinishLaunching` came: files to open at launch have arrived by then, so the welcome window shows
    /// only after it.
    var isLaunched = false
    /// From `open` until the player has loaded or refused the file; the welcome window waits for them.
    private(set) var openingCount = 0
    /// The welcome window's, newest first.
    private(set) var recentFiles: [RecentFile] = []
    /// Problems in the settings files the alert shows; `nil` once dismissed.
    var settingsAlert: [SettingsIssue]?
    /// A `.flowmodule` was opened: the player window opens the settings window, where its install is confirmed.
    var isSettingsRequested = false

    @ObservationIgnored let window = PlayerWindowController()
    /// The engine's video view; attached at launch, placed in the window by `VideoSurface`.
    @ObservationIgnored let videoView: NSView
    @ObservationIgnored private var tokens: [ObserverToken] = []
    @ObservationIgnored private var shutdownTask: Task<Void, Never>?
    @ObservationIgnored private var mcpServer: MCPServer?
    /// `flow --command` (docs/cli.md#command).
    @ObservationIgnored private var commandServer: CommandServer?
    @ObservationIgnored private var nowPlaying: NowPlaying?
    /// Resume points and per-file adjustments (docs/settings.md#playback-history); its store opens on the first file, or when the
    /// welcome window reads one already made.
    @ObservationIgnored private var history: PlaybackHistory?

    static let log = FlowLog.logger(module: "FlowMac")
    static let recentFilesLimit = 20

    /// Taken stays taken, so a late `activateModules()` cannot build a second player.
    private enum Activation {
        case pending
        case ready(Result<FlowPlayer, any Error>)
        case taken
    }

    private static var activation = Activation.pending

    /// Activates the modules ahead of `init`. `FlowApp.init` calls it before AppKit starts, so the decoder and audio
    /// warm-ups the modules begin in the background are done before a Finder launch opens its file (PERF-02).
    static func activateModules() {
        guard case .pending = activation else { return }
        activation = .ready(Result { try FlowPlayer(vocabulary: .flowUI, safeMode: isSafeMode) })
    }

    /// ⇧ held at launch or `--safe-mode`: no external modules, to recover from one that crashes at launch
    /// (docs/architecture/modules.md#external-modules).
    private static var isSafeMode: Bool {
        NSEvent.modifierFlags.contains(.shift) || ProcessInfo.processInfo.arguments.contains("--safe-mode")
    }

    private static func takeActivatedPlayer() -> Result<FlowPlayer, any Error> {
        activateModules()
        guard case .ready(let result) = activation else { preconditionFailure("AppModel is created once") }
        activation = .taken
        return result
    }

    init() {
        do {
            let player = try Self.takeActivatedPlayer().get()
            self.player = player
            playerModel = PlayerModel(player: player.api)
            // Applied while the modules were activated, so loads and the MCP server start with them.
            settings = player.settings
            moduleInstall = player.moduleInstaller.map(ModuleInstallModel.init)
            crashes = player.settings.map { CrashNoticeModel(notices: player.crashNotices, settings: $0, player: player.api) }
            startupError = nil
        } catch {
            Self.log.failure(.fault, "modules failed", error)
            player = nil
            playerModel = nil
            settings = nil
            moduleInstall = nil
            crashes = nil
            startupError = String(describing: error)
        }
        videoView = player?.makeVideoView() ?? NSView()
        nowPlaying = player.map { NowPlaying(player: $0.api) }
        history = player.map { player in
            PlaybackHistory(player: player.api, settings: player.settings) { [weak player] overrides in
                for error in player?.replaceFileOverrides(overrides) ?? [] {
                    Self.log.failure(.default, "file override", error)
                }
            }
        }
        registerFolderPlaylist()
        observe()
        // Before the window exists: a Finder launch hands over its file right after the window is made, and the load
        // then starts at once instead of after the presenter (PERF-02).
        attach(videoView)
        updateMCPServer()
        commandServer = makeCommandServer()
    }

    // MARK: Video surface

    /// Hands the video view to the engine. Immediate: the attach is under way when `init` returns, so loads from Finder
    /// or an agent wait for it instead of loading without video.
    private func attach(_ view: NSView) {
        guard let player else { return }
        Task.immediate {
            do {
                try await player.attach(view)
            } catch {
                Self.log.failure(.error, "attach failed", error)
            }
        }
    }

    /// For the menus; `nil` without a player.
    var api: (any PlayerAPI)? { player?.api }

    // MARK: Opening

    /// `start` `nil` resumes from the playback history.
    func open(_ url: URL, start: MediaTime? = nil, paused: Bool = false) {
        guard let playerModel else { return }
        openingCount += 1
        // Immediate: the lookup and building the pipeline start now, alongside the window's first frame, not after it
        // (PERF-02).
        Task.immediate { [self, history] in
            var resume = start
            if resume == nil, let history {
                let interval = FlowSignpost.beginControl(FlowSignpost.history)
                resume = await history.start(for: url)
                FlowSignpost.endControl(FlowSignpost.history, interval)
            }
            await playerModel.open(LoadRequest(url, paused: paused, start: resume))
            openingCount -= 1
        }
    }

    /// Opens a recent file from where it stopped, as Finder does.
    func open(_ file: RecentFile) {
        open(file.url)
    }

    /// `playlist-prev` and `playlist-next` open a file as Finder does, from its resume point.
    private func registerFolderPlaylist() {
        guard let player else { return }
        do {
            try player.makeVocabulary(owner: "FlowMac").registerFolderPlaylist(player: player.api) { [weak self] url in
                self?.open(url)
            }
        } catch {
            Self.log.failure(.fault, "folder playlist", error)
        }
    }

    /// Opens a `flow://open` link (docs/cli.md#url-scheme) or else the first file URL, or URL the player opens (a link
    /// dropped from a browser); for drops, Finder, and `flow`. A `.flowmodule` file is installed once confirmed in the
    /// settings window instead (docs/architecture/modules.md#installation).
    @discardableResult
    func open(_ urls: [URL]) -> Bool {
        if let moduleInstall, let module = urls.first(where: ModuleInstallModel.isModuleFile) {
            moduleInstall.prepare(module)
            isSettingsRequested = true
            return true
        }
        if let request = urls.lazy.compactMap(OpenRequest.init(url:)).first {
            open(request)
            return true
        }
        let schemes = api?.value(of: .playbackSchemes) ?? []
        guard let url = urls.first(where: { $0.isFileURL || $0.scheme.map { schemes.contains($0.lowercased()) } == true }) else {
            return false
        }
        open(url)
        return true
    }

    func showOpenPanel() {
        isImporterPresented = true
    }

    func showOpenURL() {
        isOpenURLPresented = true
    }

    func importerFinished(_ result: Result<URL, any Error>) {
        switch result {
        case .success(let url): open(url)
        case .failure(let error): playerModel?.errorMessage = error.localizedDescription
        }
    }

    // MARK: Recent files

    /// Whether the player shows the welcome window while no media is open.
    var showsWelcome: Bool {
        isLaunched && openingCount == 0
    }

    /// Reads the files played last; then checks which are missing, a volume at a time, since an offline network volume
    /// can take long. A file keeps what the last check found until checked again, so rows do not fade in and out.
    func reloadRecentFiles() async {
        guard let history else { return }
        var files = await history.recent(limit: Self.recentFilesLimit).compactMap(RecentFile.init)
        // Arrays, not a Set or Dictionary: a few files, and their specializations would cost more code than the search.
        for index in files.indices {
            files[index].isMissing = recentFiles.contains { $0.isMissing && $0.url == files[index].url }
        }
        // Each write runs the welcome window's body again.
        if files != recentFiles { recentFiles = files }
        var volumes: [(name: String, urls: [URL])] = []
        for file in files where file.url.isFileURL {
            let name = Self.volume(of: file.url)
            if let index = volumes.firstIndex(where: { $0.name == name }) {
                volumes[index].urls.append(file.url)
            } else {
                volumes.append((name, [file.url]))
            }
        }
        await withTaskGroup(of: [(URL, Bool)].self) { group in
            for volume in volumes {
                group.addTask { await Self.missing(volume.urls) }
            }
            for await results in group where !Task.isCancelled {
                for (url, isMissing) in results {
                    if let index = recentFiles.firstIndex(where: { $0.url == url }), recentFiles[index].isMissing != isMissing {
                        recentFiles[index].isMissing = isMissing
                    }
                }
            }
        }
    }

    /// Where a file's checks queue: one stuck volume holds one thread, not one per file. By path, since asking the
    /// file system for the volume could get stuck too.
    private nonisolated static func volume(of url: URL) -> String {
        let components = url.pathComponents
        return components.count > 2 && components[1] == "Volumes" ? components[2] : "/"
    }

    /// On a GCD thread, not the cooperative pool, which a stuck lookup would hold.
    private nonisolated static func missing(_ urls: [URL]) async -> [(URL, Bool)] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: urls.map { url in
                    (url, !FileManager.default.fileExists(atPath: url.path(percentEncoded: false)))
                })
            }
        }
    }

    /// Forgets `file`: its resume point and adjustments.
    func forget(_ file: RecentFile) {
        // One row per file: the history keys files by path.
        if let index = recentFiles.firstIndex(where: { $0.id == file.id }) { recentFiles.remove(at: index) }
        let path = file.url.playbackPath
        Task { [history] in await history?.forget(path) }
    }

    func forgetAll() {
        recentFiles = []
        Task { [history] in await history?.forgetAll() }
    }

    // MARK: Settings

    var isShowingSettingsAlert: Bool {
        get { settingsAlert != nil }
        set { if !newValue { settingsAlert = nil } }
    }

    /// Shows new problems; none to show once the files read cleanly.
    func settingsIssuesChanged(_ issues: [SettingsIssue]) {
        settingsAlert = issues.isEmpty ? nil : issues
    }

    /// Follows `mcp.enabled` and `mcp.port` (docs/mcp.md#enable): starts, stops, or moves the server.
    private func updateMCPServer() {
        guard let api = player?.api else { return }
        let enabled = api.value(of: .mcpEnabled)
        let port = UInt16(exactly: api.value(of: .mcpPort)) ?? MCPServer.defaultPort
        if let server = mcpServer, enabled, server.port == port { return }
        let previous = mcpServer
        mcpServer = nil
        guard enabled else {
            previous?.stop()
            return
        }
        let server = MCPServer(player: api, port: port)
        mcpServer = server
        Task {
            // The old listener must let go of its port before a new one can take it.
            await previous?.stopAndWait()
            guard mcpServer === server else { return }
            server.start()
        }
    }

    /// Quits, then opens Flow again once this process has exited: modules removed or updated while it runs take a fresh
    /// process (docs/architecture/modules.md#external-modules).
    func restart() {
        relaunch(arguments: [])
    }

    /// `restart()` without external modules, after crashes soon after launch (docs/architecture/modules.md#recovery).
    func restartInSafeMode() {
        relaunch(arguments: ["--safe-mode"])
    }

    /// Quits, then opens Flow with `arguments`.
    private func relaunch(arguments: [String]) {
        let relaunch = Process()
        relaunch.executableURL = URL(filePath: "/bin/sh")
        // Waits for this process to exit first: two at once would compete for the engine's devices and the MCP port.
        relaunch.arguments = [
            "-c", #"while /bin/kill -0 "$0" 2>/dev/null; do /bin/sleep 0.1; done; app="$1"; shift; /usr/bin/open "$app" --args "$@""#,
            String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundleURL.path,
        ] + arguments
        do {
            try relaunch.run()
        } catch {
            Self.log.failure(.error, "restart failed", error)
            return
        }
        NSApp.terminate(nil)
    }

    func shutdown() async {
        mcpServer?.stop()
        commandServer?.stop()
        // While the position is still the file's.
        await history?.flush()
        if shutdownTask == nil, let player {
            shutdownTask = Task { await player.shutdown() }
        }
        await shutdownTask?.value
    }

    // MARK: Events

    private func observe() {
        guard let api = player?.api else { return }
        let log = Self.log
        window.keepsAspect = api.value(of: .windowKeepAspect)
        tokens = [
            api.onEvent { [weak self] event in self?.handle(event) },
            // Also on `video.rotate`: with `window.keep-aspect` the window follows the new aspect ratio.
            api.observe(.videoDisplaySize) { [weak self] size in
                log.publish(.default, "video display size: \(size?.description ?? "none")")
                self?.window.fit(video: size)
            },
            api.observe(.windowKeepAspect) { [weak self] keepsAspect in self?.window.keepsAspect = keepsAspect },
            api.observe(.windowFullScreen) { [weak self] fullScreen in
                log.publish(.info, "full screen: \(fullScreen)")
                self?.window.setFullScreen(fullScreen)
            },
            api.observe(.playbackPaused) { log.publish(.info, "paused: \($0)") },
            api.observe(.playbackRate) { log.publish(.info, "rate: \($0)") },
            api.observe(.audioVolume) { log.publish(.info, "volume: \($0)") },
            api.observe(.audioMute) { log.publish(.info, "mute: \($0)") },
            api.observe(.mcpEnabled) { [weak self] _ in self?.updateMCPServer() },
            api.observe(.mcpPort) { [weak self] _ in self?.updateMCPServer() },
        ]
        window.fullScreenDidChange = { [weak api] fullScreen in
            do {
                try api?.set(.windowFullScreen, to: fullScreen)
            } catch {
                log.failure(.error, "window.fullscreen", error)
            }
        }
    }

    private func handle(_ event: PlayerEvent) {
        let log = Self.log
        switch event {
        case .fileLoaded(let url):
            // Chosen components and restart timing are logged by the engine.
            log.publish(.default, "loaded \(url.lastPathComponent)")
        case .playbackRestart, .trackSwitched:
            break
        case .seek(let target):
            log.publish(.info, "seek \(target.seconds) s")
        case .endFile(let reason):
            log.publish(.default, "end file: \(String(describing: reason))")
        }
    }
}
