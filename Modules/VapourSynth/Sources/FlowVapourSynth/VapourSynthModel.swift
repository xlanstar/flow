import Dispatch
import FlowDiagnostics
import FlowModuleAPI
import FlowModuleUI
import FlowPlayerAPI
import Foundation
import Observation
import os

/// Whether VapourSynth can run, for the module's tab.
enum VapourSynthAvailability: Equatable {
    case locating
    case found(VapourSynthInstallation)
    case unavailable(VapourSynthUnavailable)
}

/// The plugins VapourSynth loads, listed only when asked: listing starts Python.
enum VapourSynthPluginList: Equatable {
    case notListed
    case listing
    case listed([VapourSynthPlugin])
    /// Why they could not be listed, in English, as logged.
    case failed(String)
}

/// The module while active: finds VapourSynth in the background, registers `VSRuntime` and the node type once found, and
/// backs the module's tab.
@MainActor
@Observable
final class VapourSynthModel {
    typealias Locate = @Sendable (_ libraryPath: String?) throws(VapourSynthUnavailable) -> VapourSynthInstallation
    /// The library this process loaded, if any: `VapourSynthLibrary.loadedLibrary`, which tests replace.
    typealias LoadedLibrary = @Sendable () -> String?
    /// `VapourSynthPlugin.list`, which tests replace.
    typealias ListPlugins = @Sendable (VapourSynthInstallation) throws -> [VapourSynthPlugin]

    private(set) var availability = VapourSynthAvailability.locating
    /// `vapoursynth.path`: `libvsscript.dylib`, or empty to search Homebrew.
    private(set) var path = ""
    /// The imported scripts, as `scripts` last listed them.
    private(set) var scriptNames: [String] = []
    /// Why the last import or removal failed; set to `nil` to dismiss.
    var scriptError: String?
    /// The plugins of the install found, once the tab asked; reset by each search.
    private(set) var plugins = VapourSynthPluginList.notListed
    /// The imported script open in the tab's editor; set to `nil` to close it.
    var editedScript: VapourSynthScriptDraft?
    /// SVP Manager's socket, once VapourSynth and SVP are found.
    private(set) var svpSocket: SVPSocket?

    var isShowingScriptError: Bool {
        get { scriptError != nil }
        set { if !newValue { scriptError = nil } }
    }

    @ObservationIgnored let scripts: VapourSynthScripts
    @ObservationIgnored private let components: any ComponentRegistry
    @ObservationIgnored private let locate: Locate
    @ObservationIgnored private let loadedLibrary: LoadedLibrary
    @ObservationIgnored private let svp: SVPSetup
    @ObservationIgnored private let listPlugins: ListPlugins
    @ObservationIgnored private var player: (any PlayerAPI)?
    @ObservationIgnored private var ipc: MPVIPC?
    @ObservationIgnored private var runtime: VSRuntime?
    @ObservationIgnored private var registeredType = false
    @ObservationIgnored private var search: Task<Void, Never>?
    /// Bumped by each search, so a slower earlier one does not overwrite a later result.
    @ObservationIgnored private var searchID = 0
    @ObservationIgnored private var pathObservation: ObserverToken?

    /// Searches one at a time off the cooperative pool: a search can block on `vapoursynth config`, and two would write
    /// `vapoursynth.toml` together.
    private nonisolated static let searchQueue = DispatchQueue(label: "Flow.VapourSynth.Search", qos: .utility)
    /// Lists plugins off the cooperative pool: loading VapourSynth starts Python, and the core loads every plugin.
    private nonisolated static let pluginQueue = DispatchQueue(label: "Flow.VapourSynth.Plugins", qos: .userInitiated)

    init(
        components: any ComponentRegistry,
        scripts: VapourSynthScripts,
        locate: @escaping Locate,
        loadedLibrary: @escaping LoadedLibrary = { VapourSynthLibrary.loadedLibrary },
        listPlugins: @escaping ListPlugins = VapourSynthPlugin.list,
        svp: SVPSetup = .none
    ) {
        self.components = components
        self.scripts = scripts
        self.locate = locate
        self.loadedLibrary = loadedLibrary
        self.listPlugins = listPlugins
        self.svp = svp
    }

    /// Searches for `path`'s VapourSynth now and again whenever `vapoursynth.path` changes.
    func start(player: any PlayerAPI) {
        self.player = player
        pathObservation = player.observe(.vapourSynthPath) { [weak self] path in self?.find(path) }
        find(player.value(of: .vapourSynthPath))
    }

    func stop() {
        pathObservation = nil
        ipc?.stop()
        ipc = nil
        svpSocket = nil
        player = nil
        // A search still running finds nothing to register.
        searchID += 1
        search?.cancel()
        search = nil
    }

    /// Searches in the background: it reads the disk and may run `vapoursynth config`, a Python process. Once found, it
    /// also lists the imported scripts, so the node type offers them without reading the disk.
    func find(_ path: String) {
        self.path = path
        searchID += 1
        let id = searchID
        let (locate, scripts, isSVPInstalled) = (locate, scripts, svp.isInstalled)
        let libraryPath = path.isEmpty ? nil : (path as NSString).expandingTildeInPath
        availability = .locating
        plugins = .notListed
        search?.cancel()
        search = Task { @concurrent [weak self] in
            let result = await withCheckedContinuation { continuation in
                Self.searchQueue.async {
                    let result = Result { () throws(VapourSynthUnavailable) in try locate(libraryPath) }
                    var hasSVP = false
                    if case .success = result {
                        _ = try? scripts.refresh()
                        hasSVP = isSVPInstalled()
                    }
                    continuation.resume(returning: (result, hasSVP))
                }
            }
            await self?.found(result.0, hasSVP: result.1, id: id)
        }
    }

    private func found(_ result: Result<VapourSynthInstallation, VapourSynthUnavailable>, hasSVP: Bool, id: Int) {
        guard id == searchID else { return }
        search = nil
        switch result {
        case .success(let installation):
            // Python cannot be unloaded: segments would fail with this until Flow restarts.
            if let loaded = loadedLibrary(), loaded != installation.library {
                availability = .unavailable(.anotherLibraryLoaded(loaded))
            } else {
                availability = .found(installation)
            }
            scriptNames = scripts.names
            register(installation, hasSVP: hasSVP)
        case .failure(let reason):
            availability = .unavailable(reason)
            vapourSynthLog.failure(.info, "VapourSynth unavailable", reason)
        }
        // Registered types stay until the module is deactivated, so a failed search leaves their entries failing
        // with the reason instead of vanishing from the list.
        runtime?.update(result)
    }

    /// Once VapourSynth is found: no runtime or node type before, so the editor offers none. Each is registered once,
    /// so a failure of the second is retried by the next search without registering the first again. With SVP, also
    /// its node type and socket (docs/architecture/modules.md#svp).
    private func register(_ installation: VapourSynthInstallation, hasSVP: Bool) {
        do {
            if runtime == nil {
                let runtime = VSRuntime(installation: installation)
                try components.register(runtime as any NodeRuntime)
                self.runtime = runtime
            }
            if !registeredType {
                try components.register(VapourSynthScriptType(scripts: scripts))
                registeredType = true
            }
            if hasSVP, ipc == nil, let player {
                try components.register(SVPScriptType(scripts: svp.scripts))
                let ipc = MPVIPC(player: player, scripts: svp.scripts)
                self.ipc = ipc
                svpSocket = .opening
                ipc.start(paths: svp.socketPaths) { [weak self] path in self?.svpSocket = path.map(SVPSocket.open) ?? .taken }
            }
        } catch {
            // `.revoked`: the module was deactivated while searching.
            vapourSynthLog.failure(.info, "VapourSynth not registered", error)
        }
    }

    // MARK: Plugins

    /// Lists the plugins of the install found, in the background: it loads VapourSynth, starting Python, which stays
    /// loaded until Flow quits. Never at activation (PERF-02); the tab asks.
    func listInstalledPlugins() {
        guard case .found(let installation) = availability, plugins != .listing else { return }
        plugins = .listing
        let (id, listPlugins) = (searchID, listPlugins)
        Task { @concurrent [weak self] in
            let result = await withCheckedContinuation { continuation in
                Self.pluginQueue.async {
                    continuation.resume(returning: Result { try listPlugins(installation) })
                }
            }
            await self?.listed(result, id: id)
        }
    }

    private func listed(_ result: Result<[VapourSynthPlugin], any Error>, id: Int) {
        // A search since found another install, or none.
        guard id == searchID else { return }
        switch result {
        case .success(let found):
            plugins = .listed(found)
        case .failure(let error):
            plugins = .failed(String(describing: error))
            vapourSynthLog.failure(.error, "VapourSynth plugins not listed", error)
        }
    }

    // MARK: Scripts

    /// The tab's methods below call `nodeFilesChanged` if `scriptNames` changed, as `render.node-types` lists them.
    func reloadScripts(nodeFilesChanged: NodeFilesChangedAction?) {
        let names = scriptNames
        defer { if scriptNames != names { nodeFilesChanged?() } }
        do {
            scriptNames = try scripts.refresh()
        } catch .noStorage {
            scriptNames = []
        } catch {
            scriptNames = []
            scriptError = error.description
        }
    }

    /// Copies `file` in and returns its name: what the tab's Import and a node file importer for `script` call.
    @discardableResult
    func importScript(from file: URL) throws(VapourSynthError) -> String {
        defer { scriptNames = scripts.names }
        return try scripts.importScript(from: file)
    }

    func importScripts(_ files: [URL], nodeFilesChanged: NodeFilesChangedAction?) {
        let names = scriptNames
        defer { if scriptNames != names { nodeFilesChanged?() } }
        for file in files {
            do {
                try importScript(from: file)
            } catch {
                scriptError = error.description
            }
        }
    }

    /// Opens script `name` in the tab's editor, or says why it cannot be read.
    func editScript(_ name: String) {
        do {
            editedScript = try VapourSynthScriptDraft(name: name, source: scripts.script(named: name).source)
        } catch {
            scriptError = error.description
        }
    }

    /// Writes the editor's `source` over script `name` and closes the editor; on failure the editor stays open with it.
    /// The name is unchanged, so `render.node-types` is too.
    func saveScript(_ source: String, to name: String) throws(VapourSynthError) {
        try scripts.save(source, to: name)
        if editedScript?.name == name { editedScript = nil }
    }

    func removeScript(_ name: String, nodeFilesChanged: NodeFilesChangedAction?) {
        let names = scriptNames
        defer { if scriptNames != names { nodeFilesChanged?() } }
        do {
            try scripts.remove(name)
        } catch {
            scriptError = error.description
        }
        scriptNames = scripts.names
    }
}

extension PropertyKey<String> {
    /// The module's savable setting: VapourSynth's `libvsscript.dylib`, empty to search Homebrew.
    static var vapourSynthPath: Self { Self("vapoursynth.path") }
}
