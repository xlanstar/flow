@testable import FlowVapourSynth
import FlowModuleAPI
import FlowModuleUI
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import SwiftUI
import Synchronization
import Testing

/// `VapourSynthModule` with a stub search, so it runs without VapourSynth.
@MainActor
struct VapourSynthModuleTests {
    nonisolated static let installation = VapourSynthInstallation(
        library: "/brew/lib/python3.15/site-packages/vapoursynth/libvsscript.dylib", python: "/brew/bin/python3.15", release: "82"
    )
    nonisolated static let missing = VapourSynthUnavailable.notInstalled(searched: ["/nowhere"])

    let registrar: RecordingComponentRegistrar
    let player = SettingPlayer()
    let searches = Searches()

    init() {
        registrar = RecordingComponentRegistrar(player: player)
    }

    /// A module whose search finds `found` for every path, or `.notInstalled`; `loaded` is the library Python loaded.
    func makeModule(
        loaded: String? = nil, finds found: @escaping @Sendable (String?) -> VapourSynthInstallation?
    ) -> VapourSynthModule {
        let searches = searches
        return VapourSynthModule(
            locate: { path throws(VapourSynthUnavailable) in
                searches.list.withLock { $0.append((path, Thread.isMainThread)) }
                guard let installation = found(path) else { throw Self.missing }
                return installation
            },
            loadedLibrary: { loaded }
        )
    }

    @Test func registersNothingButItsSettingWithoutVapourSynth() async throws {
        let module = makeModule { _ in nil }
        try module.activate(registrar.context)
        #expect(registrar.vocabulary.properties.map(\.name) == ["vapoursynth.path"])
        #expect(registrar.vocabulary.properties.first?.isSavable == true)
        let model = try #require(module.model)
        #expect(model.availability == .locating)

        try await settled(model)
        #expect(model.availability == .unavailable(Self.missing))
        #expect(registrar.nodeRuntimes.isEmpty)
        #expect(registrar.nodeTypes.isEmpty)
    }

    @Test func searchesOffTheMainActorWithoutTouchingStorage() async throws {
        let module = makeModule { _ in nil }
        try module.activate(registrar.context)
        try await settled(#require(module.model))
        #expect(searches.list.withLock { $0.map(\.onMain) } == [false])
        #expect(searches.list.withLock { $0.map(\.path) } == [nil], "Empty searches Homebrew")
        #expect(!FileManager.default.fileExists(atPath: registrar.storage.url.path(percentEncoded: false)))
    }

    @Test func registersTheRuntimeAndScriptTypeOnceFound() async throws {
        let module = makeModule { _ in Self.installation }
        try module.activate(registrar.context)
        let model = try #require(module.model)
        try await settled(model)
        #expect(model.availability == .found(Self.installation))
        #expect(registrar.nodeRuntimes.map(\.id) == [VSRuntime.runtimeID])
        #expect(registrar.nodeTypes.map(\.id) == ["vapoursynth.script"])
        #expect(registrar.nodeTypes.first?.runtime == VSRuntime.runtimeID)
    }

    @Test func searchesAgainWhenThePathChanges() async throws {
        let module = makeModule { $0 == "/custom/libvsscript.dylib" ? nil : Self.installation }
        try module.activate(registrar.context)
        let model = try #require(module.model)
        try await settled(model)

        player.set(.vapourSynthPath, to: "/custom/libvsscript.dylib")
        #expect(model.path == "/custom/libvsscript.dylib")
        try await settled(model)
        #expect(model.availability == .unavailable(Self.missing))
        #expect(searches.list.withLock { $0.map(\.path) } == [nil, "/custom/libvsscript.dylib"])
        // The registered type stays; its entries fail with the reason instead.
        #expect(registrar.nodeTypes.count == 1)
        let runtime = try #require(registrar.nodeRuntimes.first as? any FrameRuntime)
        #expect(throws: Self.missing) {
            try runtime.makeSegment(
                [scriptNode("video_in.set_output()")],
                input: MockRootSource(spec: MockRootSource.defaultSpec, frames: []),
                maxHeldFrames: 1
            )
        }

        player.set(.vapourSynthPath, to: "~/vs/libvsscript.dylib")
        try await settled(model)
        #expect(searches.list.withLock { $0.last?.path } == NSHomeDirectory() + "/vs/libvsscript.dylib")
        #expect(model.availability == .found(Self.installation))
        #expect(registrar.nodeRuntimes.count == 1, "Registered once")
    }

    /// With SVP installed, its node type and SVP Manager's socket; deactivation closes the socket.
    @Test func registersSVPWhenInstalled() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "svp-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appending(path: "mpv.sock").path(percentEncoded: false)
        let module = VapourSynthModule(
            locate: { _ throws(VapourSynthUnavailable) in Self.installation }, loadedLibrary: { nil },
            svp: SVPSetup(isInstalled: { true }, scripts: SVPScripts(directory: directory), socketPaths: [socket])
        )
        try module.activate(registrar.context)
        let model = try #require(module.model)
        try await settled(model)
        #expect(registrar.nodeTypes.map(\.id) == ["vapoursynth.script", "vapoursynth.svp"])
        let deadline = ContinuousClock.now + .seconds(5)
        while model.svpSocket == .opening {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(model.svpSocket == .open(path: socket))

        module.deactivate()
        while FileManager.default.fileExists(atPath: socket) {
            try #require(ContinuousClock.now < deadline, "the socket file stays")
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    @Test func registersNothingAfterDeactivation() async throws {
        let gate = Gate()
        let module = VapourSynthModule(
            locate: { _ throws(VapourSynthUnavailable) in
                while !gate.isOpen.load(ordering: .acquiring) { usleep(1000) }
                return Self.installation
            },
            loadedLibrary: { nil }
        )
        try module.activate(registrar.context)
        let model = try #require(module.model)
        module.deactivate()
        gate.isOpen.store(true, ordering: .releasing)
        try await Task.sleep(for: .milliseconds(50))
        #expect(model.availability == .locating)
        #expect(registrar.nodeRuntimes.isEmpty)
    }

    @Test func listsTheImportedScriptsOnceFound() async throws {
        let directory = try registrar.storage.directory()
        try "video_in.set_output()".write(to: directory.appending(path: "b.vpy"), atomically: true, encoding: .utf8)
        try "video_in.set_output()".write(to: directory.appending(path: "a.vpy"), atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: directory) }
        let module = makeModule { _ in Self.installation }
        try module.activate(registrar.context)
        let model = try #require(module.model)
        try await settled(model)
        let type = try #require(registrar.nodeTypes.first as? VapourSynthScriptType)
        #expect(type.files(for: "script") == ["a.vpy", "b.vpy"])
        #expect(type.files(for: "other").isEmpty)
        #expect(model.scriptNames == ["a.vpy", "b.vpy"])

        let source = FileManager.default.temporaryDirectory.appending(path: "c-\(UUID().uuidString).vpy")
        try "video_in.set_output()".write(to: source, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: source) }
        let name = try model.importScript(from: source)
        #expect(type.files(for: "script") == ["a.vpy", "b.vpy", name], "Listed at once, without another search")
        model.removeScript("a.vpy", nodeFilesChanged: nil)
        #expect(type.files(for: "script") == ["b.vpy", name])
        #expect(model.scriptNames == ["b.vpy", name])
    }

    /// The Processing page imports an entry's script through the module, as its tab does.
    @Test func importsScriptsForTheProcessingPage() async throws {
        let directory = try registrar.storage.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let ui = RecordingUIRegistry()
        let module = makeModule { _ in Self.installation }
        try module.activate(ModuleContext(components: registrar, vocabulary: registrar.vocabulary, player: player, registries: [registrar.storage, ui]))
        #expect(ui.views == ["settings"])
        let importer = try #require(ui.importers.first)
        #expect(ui.importers.count == 1)
        #expect((importer.nodeType, importer.parameter) == ("vapoursynth.script", "script"))
        let model = try #require(module.model)
        try await settled(model)

        let source = FileManager.default.temporaryDirectory.appending(path: "d-\(UUID().uuidString).vpy")
        try "video_in.set_output()".write(to: source, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: source) }
        let name = try importer.importFile(source)
        let type = try #require(registrar.nodeTypes.first as? VapourSynthScriptType)
        #expect(type.files(for: "script") == [name])
        #expect(model.scriptNames == [name])
        #expect(throws: VapourSynthError.notAScript("a.txt")) { try importer.importFile(URL(filePath: "/tmp/a.txt")) }
    }

    @Test func retriesOnlyWhatFailedToRegister() async throws {
        // Takes the type's id, so the first search registers the runtime only.
        try registrar.register(MockNodeType("vapoursynth.script"))
        let module = makeModule { $0 == nil ? Self.installation : nil }
        try module.activate(registrar.context)
        let model = try #require(module.model)
        try await settled(model)
        #expect(registrar.nodeRuntimes.count == 1)

        player.set(.vapourSynthPath, to: "/gone/libvsscript.dylib")
        try await settled(model)
        // The runtime is kept and told: not registered again, so no `.duplicate`.
        let runtime = try #require(registrar.nodeRuntimes.first as? any FrameRuntime)
        #expect(registrar.nodeRuntimes.count == 1)
        #expect(throws: Self.missing) {
            try runtime.makeSegment(
                [scriptNode("video_in.set_output()")],
                input: MockRootSource(spec: MockRootSource.defaultSpec, frames: []),
                maxHeldFrames: 1
            )
        }
    }

    @Test func reportsAnotherLoadedVapourSynth() async throws {
        let module = makeModule(loaded: "/other/libvsscript.dylib") { _ in Self.installation }
        try module.activate(registrar.context)
        let model = try #require(module.model)
        try await settled(model)
        #expect(model.availability == .unavailable(.anotherLibraryLoaded("/other/libvsscript.dylib")))
        #expect(registrar.nodeTypes.count == 1, "Still registered: segments fail with the same reason")
    }

    /// Waits for the search to finish.
    private func settled(_ model: VapourSynthModel) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while model.availability == .locating {
            try #require(ContinuousClock.now < deadline, "the search did not finish")
            try await Task.sleep(for: .milliseconds(2))
        }
    }
}

/// Paths searched, and whether each search ran on the main thread.
final class Searches: Sendable {
    let list = Mutex<[(path: String?, onMain: Bool)]>([])
}

final class Gate: Sendable {
    let isOpen = Atomic(false)
}

/// The views and importers a module registers through `ModuleContext.ui`.
@MainActor
final class RecordingUIRegistry: UIRegistry {
    private(set) var views: [String] = []
    private(set) var importers: [NodeFileImporter] = []

    func register(_ placement: UIPlacement, name: String, title: String, view: @escaping @MainActor () -> AnyView) {
        views.append(name)
    }

    func register(_ importer: NodeFileImporter) {
        importers.append(importer)
    }

    func register(_ list: ModuleFileList) {}
}
