@testable import FlowSVP
import FlowModuleAPI
import FlowModuleUI
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import SwiftUI
import Testing

/// `SVPModule` with SVP's folder and socket in a temporary directory, and `render.node-types` published as the host does.
@MainActor
@Suite(.serialized)
final class SVPModuleTests {
    static let vapourSynthType = PlayerNodeType(id: "vapoursynth.script", title: "VapourSynth Script", runtime: "vapoursynth")

    let directory: URL
    let socketPath: String
    let player = SettingPlayer()
    let registrar: RecordingComponentRegistrar
    let components: PublishingComponentRegistry
    let ui = RecordingUIRegistry()

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "svp-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try "video_in.set_output()".write(to: directory.appending(path: "1a2b.py"), atomically: true, encoding: .utf8)
        socketPath = directory.appending(path: "mpv.sock").path(percentEncoded: false)
        registrar = RecordingComponentRegistrar(player: player)
        components = PublishingComponentRegistry(registrar: registrar, player: player)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    func activated(installed: Bool = true) throws -> SVPModule {
        let module = SVPModule(setup: SVPSetup(isInstalled: { installed }, scripts: SVPScripts(directory: directory), socketPaths: [socketPath]))
        try module.activate(ModuleContext(components: components, vocabulary: registrar.vocabulary, player: player, registries: [ui]))
        return module
    }

    @Test func registersNothingWithoutSVP() throws {
        components.offered = [Self.vapourSynthType]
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

        components.offered = [Self.vapourSynthType]
        #expect(registrar.nodeTypes.map(\.id) == ["vapoursynth.svp"])
        #expect(registrar.nodeTypes.first?.isAddable == false)
        #expect(components.typeChanges == ["register vapoursynth.svp"], "Publishing from within registers it once")
        try await waitUntil { model.socket == .open(path: self.socketPath) }

        let client = try MPVTestClient(path: socketPath)
        let file = directory.appending(path: "1a2b.py").path(percentEncoded: false)
        #expect(try await client.request(["vf", "add", "@svp:vapoursynth=\(file):4:25"], id: 1)["error"] as? String == "success")
        #expect(player.value(of: .renderFrameNodes).map { $0["type"] } == [.string("vapoursynth.svp")])

        components.offered = []
        #expect(registrar.nodeTypes.isEmpty)
        #expect(components.typeChanges.last == "unregister vapoursynth.svp")
        #expect(components.typeChanges.count == 2, "Publishing from within unregisters it once")
        #expect(model.socket == nil)
        #expect(player.value(of: .renderFrameNodes).isEmpty, "SVP's entry goes with VapourSynth")
        try await waitUntil { !FileManager.default.fileExists(atPath: self.socketPath) }

        components.offered = [Self.vapourSynthType]
        #expect(registrar.nodeTypes.map(\.id) == ["vapoursynth.svp"])
        #expect(components.typeChanges.count == 3)
        try await waitUntil { model.socket == .open(path: self.socketPath) }
    }

    @Test func deactivationClosesTheSocket() async throws {
        components.offered = [Self.vapourSynthType]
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

/// Records through `RecordingComponentRegistrar` and, as `PlayerSession` does, publishes `render.node-types` after each
/// node type change, from within the call: the module's observer runs again before `register` returns.
@MainActor
final class PublishingComponentRegistry: ComponentRegistry {
    /// Other modules' types, e.g. VapourSynth's; setting it publishes the list.
    var offered: [PlayerNodeType] = [] {
        didSet { publish() }
    }

    /// Each `register` and `unregister` of a node type, in order.
    private(set) var typeChanges: [String] = []
    private let registrar: RecordingComponentRegistrar
    private let player: SettingPlayer

    init(registrar: RecordingComponentRegistrar, player: SettingPlayer) {
        self.registrar = registrar
        self.player = player
    }

    func register(_ type: any NodeType) throws(RegistrationError) {
        typeChanges.append("register \(type.id)")
        try registrar.register(type)
        publish()
    }

    func unregister(_ type: any NodeType) throws(RegistrationError) {
        typeChanges.append("unregister \(type.id)")
        registrar.unregister(type)
        publish()
    }

    func register(_ factory: any MediaSourceFactory) { registrar.register(factory) }
    func register(_ factory: any DemuxerFactory) { registrar.register(factory) }
    func register(_ factory: any VideoDecoderFactory) { registrar.register(factory) }
    func register(_ factory: any AudioDecoderFactory) { registrar.register(factory) }
    func register(_ factory: any SubtitleDecoderFactory) { registrar.register(factory) }
    func register(_ factory: any SubtitleRendererFactory) { registrar.register(factory) }
    func register(_ factory: any AudioOutputFactory) { registrar.register(factory) }
    func register(_ factory: any PresenterFactory) { registrar.register(factory) }
    func register(_ runtime: any NodeRuntime) throws(RegistrationError) { try registrar.register(runtime) }
    func register(_ node: any RenderNode) throws(RegistrationError) { try registrar.register(node) }
    func unregister(_ node: any RenderNode) { registrar.unregister(node) }

    private func publish() {
        let types = registrar.nodeTypes.map { PlayerNodeType(id: $0.id, title: $0.title, runtime: $0.runtime.rawValue, isAddable: $0.isAddable) }
        player.set(.renderNodeTypes, to: offered + types)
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
