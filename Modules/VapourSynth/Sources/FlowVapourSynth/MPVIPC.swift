import AppKit
import FlowDiagnostics
import FlowMedia
import FlowPlayerAPI
import Foundation
import os

/// mpv's JSON IPC, as much as SVP Manager uses, so SVP interpolates frames in Flow as in mpv and IINA
/// (docs/architecture/modules.md#svp): it reads the video's properties, then adds its script with `vf add`, which becomes
/// a `vapoursynth.svp` entry of `render.frame-nodes`; like mpv's `vf`, a runtime adjustment never saved.
@MainActor
final class MPVIPC {
    /// SVP Manager's default `main.setup.mpv`: the paths it polls for a player.
    nonisolated static let socketPaths = ["/tmp/mpvsocket", "/tmp/iinasocket"]
    /// `mpv-version`: SVP requires 0.38 or later.
    static let version = "mpv v0.41.0"

    /// SVP's filter, `@<label>:vapoursynth=<file>:<buffered-frames>:<concurrent-frames>`.
    struct Filter {
        var label: String?
        /// `file`, `buffered-frames`, `concurrent-frames`; the last two optional.
        var options: [String]
        var file: String { options[0] }

        init?(_ text: Substring) {
            var text = text
            if text.hasPrefix("@"), let colon = text.firstIndex(of: ":") {
                label = String(text[text.index(after: text.startIndex)..<colon])
                text = text[text.index(after: colon)...]
            }
            guard text.hasPrefix("vapoursynth=") else { return nil }
            options = text.dropFirst(12).split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        }

        /// Without the label, as `vf remove` may name it.
        var spec: String {
            "vapoursynth=" + options.joined(separator: ":")
        }

        /// The `vf` property's entry.
        var json: [String: Any] {
            var params: [String: Any] = [:]
            for (key, value) in zip(["file", "buffered-frames", "concurrent-frames"], options) {
                params[key] = value
            }
            var json: [String: Any] = ["name": "vapoursynth", "enabled": true, "params": params]
            json["label"] = label
            return json
        }
    }

    private let player: any PlayerAPI
    private let scripts: SVPScripts
    /// How long the filter outlives its last client: SVP reconnects within a second after each file and stays connected
    /// while it runs, and a filter left once it quits would run its last script on every later file.
    private let filterGrace: Duration
    private var server: MPVSocketServer?
    private var socketPath: String?
    /// Usually one, SVP Manager; arrays rather than dictionaries keep the binary small.
    private var clients: [Int32] = []
    private struct Observation {
        let client: Int32
        let id: Int
        let name: String
    }

    /// `observe_property` ids and names.
    private var observed: [Observation] = []
    private var tokens: [ObserverToken] = []
    private var screenObserver: (any NSObjectProtocol)?
    /// What SVP added and has not removed: `vf` lists it, and `render.frame-nodes` keeps an entry running `script`.
    private var filter: (spec: Filter, script: String)?
    private(set) var filterRemoval: Task<Void, Never>?
    private var displayNames: [String] = []

    init(player: any PlayerAPI, scripts: SVPScripts, filterGrace: Duration = .seconds(5)) {
        self.player = player
        self.scripts = scripts
        self.filterGrace = filterGrace
    }

    /// Binds the socket off the main thread and reports its path, `nil` if other players use every path.
    func start(paths: [String] = MPVIPC.socketPaths, bound: @escaping @MainActor (String?) -> Void = { _ in }) {
        guard server == nil else { return }
        // FIFO, unlike tasks: a client's requests are answered in order.
        let server = MPVSocketServer { [weak self] client, line in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.receive(line, from: client) } }
        } onClose: { [weak self] client in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.closed(client) } }
        }
        self.server = server
        server.queue.async {
            let path = server.start(paths: paths)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    self?.socketPath = path
                    bound(path)
                }
            }
        }
        displayNames = Self.currentDisplayNames()
        tokens = [
            player.observe(.playbackPath) { [weak self] _ in self?.changed("path") },
            // settings.json replaces the list when it changes; the filter stays until SVP removes it.
            player.observe(.renderFrameNodes) { [weak self] _ in self?.applyFilter() },
            player.onEvent { [weak self] event in
                switch event {
                case .seek: self?.broadcast(["event": "seek"])
                case .playbackRestart: self?.broadcast(["event": "playback-restart"])
                default: break
                }
            },
        ]
        screenObserver = NotificationCenter.default.addObserver(forName: NSWindow.didChangeScreenNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { [weak self] in
                guard let self, case let names = Self.currentDisplayNames(), names != displayNames else { return }
                displayNames = names
                changed("display-names")
            }
        }
    }

    /// Closes the socket and removes the filter's entry.
    func stop() {
        tokens = []
        screenObserver.map(NotificationCenter.default.removeObserver)
        screenObserver = nil
        if let server { server.queue.async { server.stop() } }
        server = nil
        socketPath = nil
        clients = []
        observed = []
        filterRemoval?.cancel()
        filter = nil
        applyFilter()
    }

    // MARK: Requests

    func receive(_ line: Data, from client: Int32) {
        if !clients.contains(client) {
            clients.append(client)
            filterRemoval?.cancel()
        }
        let request = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
        let command = request?["command"] as? [Any] ?? []
        let arguments = (command.dropFirst().first, command.dropFirst(2).first)
        var reply: [String: Any] = ["request_id": request?["request_id"] ?? 0, "error": "success"]
        var observation: (id: Int, name: String)?
        switch command.first as? String {
        case "get_property":
            if let name = arguments.0 as? String, let value = value(of: name) {
                reply["data"] = value
            } else {
                reply["error"] = "property unavailable"
            }
        case "set_property":
            if arguments.0 as? String == "pause", let paused = arguments.1 as? Bool, (try? player.set(.playbackPaused, to: paused)) != nil {
                break
            }
            reply["error"] = "error running command"
        case "observe_property":
            if let id = arguments.0 as? Int, let name = arguments.1 as? String {
                observed.append(Observation(client: client, id: id, name: name))
                observation = (id, name)
            } else {
                reply["error"] = "invalid parameter"
            }
        case "request_log_messages":
            break
        case "vf":
            if let operation = arguments.0 as? String, let list = arguments.1 as? String, vf(operation, list) {
                reply["data"] = NSNull()
            } else {
                reply["error"] = "error running command"
            }
        default:
            reply["error"] = "invalid parameter"
        }
        send(reply, to: client)
        // mpv sends an observed property's value right after the reply.
        if let observation { send(propertyChange(id: observation.id, name: observation.name), to: client) }
    }

    /// mpv's value of a property SVP reads; `nil` while unavailable, e.g. without media.
    private func value(of name: String) -> Any? {
        switch name {
        case "mpv-version": return Self.version
        case "input-ipc-server": return socketPath ?? ""
        case "working-directory": return FileManager.default.currentDirectoryPath
        case "user-data": return [String: Any]()
        case "display-names": return displayNames
        case "vf": return filter.map { [$0.spec.json] } ?? []
        default: break
        }
        guard let path = player.value(of: .playbackPath) else { return nil }
        switch name {
        case "path": return path
        case "pause": return player.value(of: .playbackPaused)
        case "duration": return player.value(of: .playbackDuration)?.seconds
        default: break
        }
        // One read per request: SVP polls estimated-vf-fps every second.
        let statistics = player.statistics
        guard let video = statistics.video?.source else { return nil }
        switch name {
        case "video-params": return MPVFormat.videoParams(video)
        case "video-codec": return MPVFormat.codecName(video.codec)
        case "container-fps": return video.frameRate?.perSecond
        case "estimated-vf-fps", "estimated-frame-number":
            // What the display gets: the last segment's output rate.
            guard let rate = (statistics.frameSegments.last { $0.bypassReason == nil }?.frameRate ?? video.frameRate)?.perSecond
            else { return nil }
            return name == "estimated-vf-fps" ? rate : Int(player.value(of: .playbackPosition).seconds * rate)
        // Flow's decoders output progressive frames.
        case "video-frame-info": return ["picture-type": "I", "interlaced": false, "tff": false, "repeat": false]
        default: return nil
        }
    }

    // MARK: Filter

    /// `add` takes one `vapoursynth` filter whose script is in SVP's folder; `remove` and `clr` remove it.
    private func vf(_ operation: String, _ list: String) -> Bool {
        let items = list.split(separator: ",")
        switch operation {
        case "add", "append", "set":
            guard items.count == 1, let spec = Filter(items[0]), FileManager.default.fileExists(atPath: spec.file),
                  let script = scripts.add(path: spec.file) else {
                vapourSynthLog.publish(.info, "mpv IPC: vf \(operation) \(list) is not a script in SVP's folder")
                return false
            }
            filter = (spec, script)
        case "remove", "del":
            if let spec = filter?.spec, items.contains(where: { $0 == spec.spec || spec.label.map { "@" + $0 } == String($0) }) {
                filter = nil
            }
        case "clr":
            filter = nil
        default:
            return false
        }
        applyFilter()
        return true
    }

    /// Keeps one entry running the filter's script last in `render.frame-nodes`, or none without a filter.
    private func applyFilter() {
        let type = PropertyValue.string(SVPScriptType.typeID)
        let nodes = player.value(of: .renderFrameNodes)
        var updated = nodes.filter { $0["type"] != type }
        if let script = filter?.script {
            updated.append(["type": type, "bypass": .bool(false), SVPScriptType.scriptParameter: .string(script)])
        }
        // The other entries are kept as they are, so the same count and last entry mean the same list; normalizing
        // leaves the entry as written, so writing it once settles.
        if updated.count == nodes.count, updated.last?["type"] == nodes.last?["type"],
           updated.last?[SVPScriptType.scriptParameter] == nodes.last?[SVPScriptType.scriptParameter] { return }
        do {
            try player.set(.renderFrameNodes, to: updated)
        } catch {
            vapourSynthLog.failure(.error, "mpv IPC: cannot set render.frame-nodes", error)
        }
    }

    private func closed(_ client: Int32) {
        clients.removeAll { $0 == client }
        observed.removeAll { $0.client == client }
        guard clients.isEmpty, filter != nil else { return }
        filterRemoval?.cancel()
        filterRemoval = Task { [weak self, filterGrace] in
            try? await Task.sleep(for: filterGrace)
            guard !Task.isCancelled, let self, clients.isEmpty else { return }
            filter = nil
            applyFilter()
        }
    }

    // MARK: Events

    private func changed(_ name: String) {
        for observation in observed where observation.name == name {
            send(propertyChange(id: observation.id, name: name), to: observation.client)
        }
    }

    /// Without `data` while the property is unavailable, as mpv sends it.
    private func propertyChange(id: Int, name: String) -> [String: Any] {
        var event: [String: Any] = ["event": "property-change", "id": id, "name": name]
        event["data"] = value(of: name)
        return event
    }

    private func broadcast(_ event: [String: Any]) {
        for client in clients {
            send(event, to: client)
        }
    }

    private func send(_ message: [String: Any], to client: Int32) {
        guard let server, let data = try? JSONSerialization.data(withJSONObject: message, options: .withoutEscapingSlashes) else { return }
        server.send(data, to: client)
    }

    /// mpv's name of the main window's screen: `localizedName (serial number)`.
    private static func currentDisplayNames() -> [String] {
        let app = NSApp as NSApplication?
        guard let screen = app?.mainWindow?.screen ?? NSScreen.main,
              let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return [] }
        return ["\(screen.localizedName) (\(CGDisplaySerialNumber(number.uint32Value)))"]
    }
}
