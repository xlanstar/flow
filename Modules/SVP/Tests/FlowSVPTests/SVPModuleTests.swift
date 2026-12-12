@testable import FlowSVP
import FlowModuleAPI
import FlowModuleUI
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import SwiftUI
import Testing

/// `SVPModule` with SVP's folder and socket in a temporary directory, and `render.node-types` set by the test.
@MainActor
@Suite(.serialized)
final class SVPModuleTests {
    static let vapourSynthType = PlayerNodeType(id: "vapoursynth.script", title: "VapourSynth Script", runtime: "vapoursynth")

    let directory: URL
    let socketPath: String
    let player = SettingPlayer()
    let registrar: RecordingComponentRegistrar
    let ui = RecordingUIRegistry()

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "svp-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try "video_in.set_output()".write(to: directory.appending(path: "1a2b.py"), atomically: true, encoding: .utf8)
        socketPath = directory.appending(path: "mpv.sock").path(percentEncoded: false)
        registrar = RecordingComponentRegistrar(player: player)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    func activated(installed: Bool = true) throws -> SVPModule {
        let module = SVPModule(setup: SVPSetup(isInstalled: { installed }, scripts: SVPScripts(directory: directory), socketPaths: [socketPath]))
        try module.activate(ModuleContext(components: registrar, vocabulary: registrar.vocabulary, player: player, registries: [ui]))
        return module
    }

    @Test func registersNothingWithoutSVP() throws {
        player.set(.renderNodeTypes, to: [Self.vapourSynthType])
        let module = try activated(installed: false)
        #expect(module.model == nil)
        #expect(ui.views.isEmpty, "No tab")
        #expect(registrar.nodeTypes.isEmpty)
    }

    /// The tab shows at once; the node type and socket follow VapourSynth's node type as it comes and goes.
    @Test func followsVapourSynthsNodeType() async throws {
        let module = try activated()
        defer { module.deactivate() }
        let model = try #require(module.model)
        #expect(ui.views == ["settings"])
        #expect(registrar.nodeTypes.isEmpty)
        #expect(model.socket == nil)

        player.set(.renderNodeTypes, to: [Self.vapourSynthType])
        #expect(registrar.nodeTypes.map(\.id) == ["vapoursynth.svp"])
        #expect(registrar.nodeTypes.first?.isAddable == false)
        try await waitUntil { model.socket == .open(path: self.socketPath) }

        let client = try MPVTestClient(path: socketPath)
        let file = directory.appending(path: "1a2b.py").path(percentEncoded: false)
        #expect(try await client.request(["vf", "add", "@svp:vapoursynth=\(file):4:25"], id: 1)["error"] as? String == "success")
        #expect(player.value(of: .renderFrameNodes).map { $0["type"] } == [.string("vapoursynth.svp")])

        player.set(.renderNodeTypes, to: [])
        #expect(registrar.nodeTypes.isEmpty)
        #expect(model.socket == nil)
        #expect(player.value(of: .renderFrameNodes).isEmpty, "SVP's entry goes with VapourSynth")
        try await waitUntil { !FileManager.default.fileExists(atPath: self.socketPath) }

        player.set(.renderNodeTypes, to: [Self.vapourSynthType])
        #expect(registrar.nodeTypes.map(\.id) == ["vapoursynth.svp"])
        try await waitUntil { model.socket == .open(path: self.socketPath) }
    }

    @Test func deactivationClosesTheSocket() async throws {
        player.set(.renderNodeTypes, to: [Self.vapourSynthType])
        let module = try activated()
        let model = try #require(module.model)
        try await waitUntil { model.socket == .open(path: self.socketPath) }

        module.deactivate()
        #expect(model.socket == nil)
        try await waitUntil { !FileManager.default.fileExists(atPath: self.socketPath) }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            try #require(ContinuousClock.now < deadline, "timed out")
            try await Task.sleep(for: .milliseconds(2))
        }
    }
}

/// The views a module registers through `ModuleContext.ui`.
@MainActor
final class RecordingUIRegistry: UIRegistry {
    private(set) var views: [String] = []

    func register(_ placement: UIPlacement, name: String, title: String, view: @escaping @MainActor () -> AnyView) {
        views.append(name)
    }

    func register(_ importer: NodeFileImporter) {}
    func register(_ list: ModuleFileList) {}
}
