import FlowModuleAPI
import FlowPlayerAPI
import FlowVapourSynth
import Foundation
import Synchronization

/// Where Flow looks for SVP, and the socket SVP Manager connects to; tests replace them.
struct SVPSetup: Sendable {
    /// Whether SVP is installed; read once, at activation.
    var isInstalled: @Sendable () -> Bool
    var scripts: SVPScripts
    var socketPaths: [String]

    /// SVP 4 Mac's folder, which tells that it is installed; in an app only, so tests and benchmarks on a Mac with SVP
    /// leave SVP Manager's sockets to the player the user watches.
    static let installed = SVPSetup(
        isInstalled: {
            Bundle.main.bundleURL.pathExtension == "app"
                && FileManager.default.fileExists(atPath: SVPScripts.supportDirectory.path(percentEncoded: false))
        },
        scripts: SVPScripts(),
        socketPaths: MPVIPC.socketPaths
    )
}

/// The scripts SVP Manager added through the mpv IPC socket in this launch, files it writes to its `scripts` folder.
/// An entry runs only one of them: entries also come from settings.json, MCP, and the CLI, which must not name a script
/// SVP did not choose.
final class SVPScripts: Sendable {
    /// SVP 4's folder on macOS; its existence tells that SVP is installed.
    static var supportDirectory: URL {
        URL.homeDirectory.appending(path: "Library/Application Support/SVP4", directoryHint: .isDirectory)
    }

    let directory: URL
    private let added = Mutex<Set<String>>([])

    init(directory: URL = SVPScripts.supportDirectory.appending(path: "scripts", directoryHint: .isDirectory)) {
        self.directory = directory
    }

    var names: [String] {
        added.withLock { $0.sorted() }
    }

    /// The name of `path` once SVP adds it; `nil` if it is not a script directly in `directory`.
    func add(path: String) -> String? {
        let file = URL(filePath: path, directoryHint: .notDirectory).standardizedFileURL
        guard file.deletingLastPathComponent().path(percentEncoded: false) == directory.standardizedFileURL.path(percentEncoded: false)
        else { return nil }
        let name = file.lastPathComponent
        guard Self.isScript(name) else { return nil }
        added.withLock { _ = $0.insert(name) }
        return name
    }

    /// The script SVP added as `name`, read now.
    func script(named name: String) throws(SVPError) -> VapourSynthScript {
        guard added.withLock({ $0.contains(name) }) else { throw .scriptNotAdded(name) }
        do {
            let source = try String(contentsOf: directory.appending(path: name, directoryHint: .notDirectory), encoding: .utf8)
            return VapourSynthScript(source: source, name: name)
        } catch {
            throw .scriptFile(name: name, reason: error.localizedDescription)
        }
    }

    /// SVP names them `<hash>.py`; `NodeParameter.normalize` rejects a leading `.` too.
    private static func isScript(_ name: String) -> Bool {
        !name.hasPrefix(".") && name.hasSuffix(".py")
    }
}

/// "SVP": the script SVP Manager runs on the video, as mpv's `vf add @svp:vapoursynth=…` adds it
/// (docs/architecture/modules.md#svp). The mpv IPC socket writes its entries; its `script` names the file.
struct SVPScriptType: NodeType {
    static let typeID = "vapoursynth.svp"
    static let scriptParameter = "script"

    let scripts: SVPScripts

    var id: String { Self.typeID }
    var title: LocalizedStringResource { .svp("SVP") }
    var runtime: RuntimeID { VSRuntime.runtimeID }
    /// The mpv IPC socket replaces every entry of it with SVP's, so one users add never runs.
    var isAddable: Bool { false }

    var parameters: [NodeParameter] {
        [NodeParameter(name: Self.scriptParameter, title: .svp("Script"), kind: .file(extensions: ["py"]), defaultValue: .string(""))]
    }

    func files(for parameter: String) -> [String] {
        parameter == Self.scriptParameter ? scripts.names : []
    }

    func make(_ arguments: [String: PropertyValue]) throws -> [any RenderNode] {
        let name = String(propertyValue: arguments[Self.scriptParameter] ?? .string("")) ?? ""
        guard !name.isEmpty else { throw SVPError.noScript }
        return try [SVPScriptNode(script: scripts.script(named: name))]
    }
}

/// A `vapoursynth.svp` entry's node: the script SVP Manager chose.
final class SVPScriptNode: VapourSynthFilterNode {
    let script: VapourSynthScript
    let descriptor = NodeDescriptor(id: SVPScriptType.typeID, placement: .frame)

    init(script: VapourSynthScript) {
        self.script = script
    }

    func setQuality(_ level: Int) {}
}
