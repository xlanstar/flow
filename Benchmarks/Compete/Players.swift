import AppKit
import BenchmarkSupport
import Foundation

/// A player under comparison (docs/benchmark.md#comparison-with-other-players), launched on screen as its own process.
struct Player: Sendable {
    enum Kind: Sendable {
        case flow
        case iina
        case mpv
        case vlc
        case quickTimePlayer
    }

    var kind: Kind
    /// Scenario name prefix.
    var name: String
    /// Process name, for `proc_name` matching and AppleScript.
    var processName: String
    /// App bundle, or the `mpv` executable.
    var location: URL?

    static let all: [Player] = [
        Player(kind: .flow, name: "flow", processName: "Flow", location: FlowApp.url),
        Player(kind: .iina, name: "iina", processName: "IINA", location: existing("/Applications/IINA.app")),
        Player(kind: .mpv, name: "mpv", processName: "mpv", location: executable(named: "mpv")),
        Player(kind: .vlc, name: "vlc", processName: "VLC", location: existing("/Applications/VLC.app")),
        Player(
            kind: .quickTimePlayer,
            name: "quicktime-player",
            processName: "QuickTime Player",
            location: existing("/System/Applications/QuickTime Player.app")
        ),
    ]

    /// Why the player cannot run; `nil` when it can.
    var missing: String? {
        guard location == nil else { return nil }
        return switch kind {
        case .flow: FlowApp.missing
        case .iina: "IINA not installed in /Applications"
        case .mpv: "mpv not found in PATH"
        case .vlc: "VLC not installed in /Applications"
        case .quickTimePlayer: "QuickTime Player not found in /System/Applications"
        }
    }

    /// Same window in points for every player, so drawable size and compositing match.
    static let windowFrame = (x: 0, y: 40, width: 1280, height: 720)

    private static func existing(_ path: String) -> URL? {
        FileManager.default.fileExists(atPath: path) ? URL(filePath: path) : nil
    }

    private static func executable(named name: String) -> URL? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let directories = path.split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"]
        return directories.lazy.map { URL(filePath: $0).appending(path: name) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path(percentEncoded: false)) }
    }
}

/// A running player; `finish()` quits it and restores the defaults it saved.
@MainActor
final class RunningPlayer {
    let pid: Int32
    private let player: Player
    private let process: Process?
    private let savedDefaults: SavedDefaults?

    private init(pid: Int32, player: Player, process: Process?, savedDefaults: SavedDefaults?) {
        self.pid = pid
        self.player = player
        self.process = process
        self.savedDefaults = savedDefaults
    }

    /// Opens `url` and waits for the player's process. Fails if an instance already runs: it would receive the file.
    static func launch(_ player: Player, url: URL) async throws -> RunningPlayer {
        guard let location = player.location else { throw BenchmarkFailure(player.missing ?? player.name) }
        guard ProcessLister.pids(named: player.processName).isEmpty else {
            throw BenchmarkFailure("\(player.processName) is already running; quit it first")
        }
        switch player.kind {
        case .flow:
            let defaults = SavedDefaults(bundle: location)
            let configuration = NSWorkspace.OpenConfiguration.benchmark
            configuration.arguments += FlowApp.arguments
            let app = try await NSWorkspace.shared.open([url], withApplicationAt: location, configuration: configuration)
            return RunningPlayer(pid: app.processIdentifier, player: player, process: nil, savedDefaults: defaults)
        case .iina:
            let defaults = SavedDefaults(bundle: location)
            // IINA's URL scheme passes mpv options; `iina-cli` runs IINA in the foreground, which drops the file.
            var components = URLComponents()
            components.scheme = "iina"
            components.host = "open"
            let file = url.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? url.absoluteString
            components.percentEncodedQueryItems = [
                URLQueryItem(name: "url", value: file),
                URLQueryItem(name: "mpv_resume-playback", value: "no"),
                URLQueryItem(name: "mpv_save-position-on-quit", value: "no"),
                URLQueryItem(name: "mpv_hwdec", value: "videotoolbox"),
            ]
            guard let link = components.url else { throw BenchmarkFailure("cannot build IINA URL for \(url)") }
            let app = try await NSWorkspace.shared.open([link], withApplicationAt: location, configuration: .benchmark)
            return RunningPlayer(pid: app.processIdentifier, player: player, process: nil, savedDefaults: defaults)
        case .mpv:
            // No user config, so every machine measures the same options; VideoToolbox like the other players.
            let process = try run(location, ["--no-config", "--hwdec=videotoolbox", "--force-window=yes", "--no-terminal", url.path])
            return RunningPlayer(pid: process.processIdentifier, player: player, process: process, savedDefaults: nil)
        case .vlc:
            // Without `VLCFirstRun` a modal metadata prompt blocks playback; Sparkle prompts on the second launch.
            let defaults = SavedDefaults(
                bundle: location,
                overriding: ["VLCFirstRun": Date() as CFDate, "SUEnableAutomaticChecks": kCFBooleanFalse]
            )
            // `--ignore-config` skips vlcrc; the window keeps its size until `placeWindow()`.
            let process = try run(location.appending(path: "Contents/MacOS/VLC"), [
                "--ignore-config", "--videotoolbox", "--macosx-continue-playback=2", "--no-macosx-recentitems",
                "--no-macosx-video-autoresize", "--no-video-title-show", url.path,
            ], quiet: true)
            return RunningPlayer(pid: process.processIdentifier, player: player, process: process, savedDefaults: defaults)
        case .quickTimePlayer:
            // Sandboxed: its window frames live in its container, which this process cannot write.
            let app = try await NSWorkspace.shared.open([url], withApplicationAt: location, configuration: .benchmark)
            let running = RunningPlayer(pid: app.processIdentifier, player: player, process: nil, savedDefaults: nil)
            // QuickTime opens paused; wait up to 5 s for the document.
            let script = """
            tell application "\(player.processName)"
                repeat 50 times
                    if (count documents) > 0 then exit repeat
                    delay 0.1
                end repeat
                play front document
            end tell
            """
            guard await osascript(script) else {
                await running.finish()
                throw BenchmarkFailure("cannot play in QuickTime Player; allow Automation for it in System Settings")
            }
            return running
        }
    }

    /// Brings the window to the front at `Player.windowFrame`; `false` if AppleScript was denied (Accessibility).
    func placeWindow() async -> Bool {
        let frame = Player.windowFrame
        let script = """
        tell application "System Events" to tell (first process whose unix id is \(pid))
            set frontmost to true
            set position of front window to {\(frame.x), \(frame.y)}
            set size of front window to {\(frame.width), \(frame.height)}
        end tell
        """
        return await Self.osascript(script)
    }

    func finish() async {
        if let process {
            process.terminate()
        } else {
            NSRunningApplication(processIdentifier: pid)?.terminate()
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while kill(pid, 0) == 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        if kill(pid, 0) == 0 {
            FileHandle.standardError.write(Data("warning: \(player.processName) did not quit; killed\n".utf8))
            kill(pid, SIGKILL)
        }
        savedDefaults?.restore()
    }

    /// `false` if the script failed, e.g. Automation or Accessibility was denied.
    private static func osascript(_ script: String) async -> Bool {
        guard let process = try? run(URL(filePath: "/usr/bin/osascript"), ["-e", script], quiet: true) else { return false }
        while process.isRunning {
            try? await Task.sleep(for: .milliseconds(50))
        }
        return process.terminationStatus == 0
    }

    private static func run(_ executable: URL, _ arguments: [String], quiet: Bool = false) throws -> Process {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        if quiet { process.standardError = FileHandle.nullDevice }
        try process.run()
        return process
    }
}

@MainActor
extension NSWorkspace.OpenConfiguration {
    /// Frontmost, and neither restoring nor saving windows, which would play another run's file.
    static var benchmark: NSWorkspace.OpenConfiguration {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.arguments = ["-ApplePersistenceIgnoreState", "YES", "-NSQuitAlwaysKeepsWindows", "NO"]
        return configuration
    }
}

/// `NSWindow Frame …` defaults of an app and the keys a run overrides, restored after the run so it does not change the
/// user's layout or settings.
struct SavedDefaults {
    private let domain: CFString
    private let overridden: Set<String>
    private let values: [String: Any]

    init?(bundle: URL, overriding overrides: [String: CFPropertyList] = [:]) {
        guard let identifier = Bundle(url: bundle)?.bundleIdentifier else { return nil }
        domain = identifier as CFString
        overridden = Set(overrides.keys)
        values = Self.saved(in: domain, overridden)
        guard !overrides.isEmpty else { return }
        for (key, value) in overrides {
            CFPreferencesSetAppValue(key as CFString, value, domain)
        }
        CFPreferencesAppSynchronize(domain)
    }

    func restore() {
        for key in Self.saved(in: domain, overridden).keys where values[key] == nil {
            CFPreferencesSetAppValue(key as CFString, nil, domain)
        }
        for (key, value) in values {
            CFPreferencesSetAppValue(key as CFString, value as CFPropertyList, domain)
        }
        CFPreferencesAppSynchronize(domain)
    }

    private static func saved(in domain: CFString, _ overridden: Set<String>) -> [String: Any] {
        CFPreferencesAppSynchronize(domain)
        let keys = CFPreferencesCopyKeyList(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String] ?? []
        var result: [String: Any] = [:]
        for key in keys where key.hasPrefix("NSWindow Frame") || overridden.contains(key) {
            result[key] = CFPreferencesCopyAppValue(key as CFString, domain)
        }
        return result
    }
}
