@testable import FlowUserShaders
import FlowMetal
import FlowModuleAPI
import FlowModuleUI
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import SwiftUI
import Testing

/// The module: its properties, imports, and the nodes it registers for `render.user-shaders`
/// (docs/architecture/modules.md#usershaders).
@MainActor
@Suite("User shaders module")
final class UserShadersModuleTests {
    let registrar: RecordingComponentRegistrar
    let player: StubPlayer
    let module = UserShadersModule(cacheDirectory: nil)
    let files = FileManager.default.temporaryDirectory.appending(path: "FlowUserShaderFiles-\(UUID())", directoryHint: .isDirectory)

    init() throws {
        let player = StubPlayer()
        registrar = RecordingComponentRegistrar(player: player)
        player.vocabulary = registrar.vocabulary
        self.player = player
        try module.activate(registrar.context)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: files)
    }

    /// Writes `text` to a file named `name` outside the module, as a user's file before import.
    func file(_ name: String, _ text: String) throws -> URL {
        let url = files.appending(path: name)
        try Data(text.utf8).write(to: url)
        return url
    }

    var nodes: [UserShaderNode] { registrar.renderNodes.compactMap { $0 as? UserShaderNode } }

    static let invert = """
    //!PARAM strength
    //!TYPE float
    1.0
    //!PARAM taps
    //!TYPE DEFINE
    2
    //!HOOK MAIN
    //!BIND HOOKED
    vec4 hook() { return vec4(1.0) - HOOKED_tex(HOOKED_pos) * strength; }
    """

    static let sharpen = """
    //!FLOW \(Metal4ShaderABI.major)
    //!HOOK MAIN
    //!HOOK SCALED
    //!BIND HOOKED
    vec4 hook() { return HOOKED_tex(HOOKED_pos); }
    """

    static let passThrough = """
    //!HOOK MAIN
    //!BIND HOOKED
    vec4 hook() { return HOOKED_tex(HOOKED_pos); }
    """

    @Test("Registers both properties as savable")
    func properties() throws {
        let names = registrar.vocabulary.properties.filter(\.isSavable).map(\.name)
        #expect(names == ["render.user-shaders", "render.user-shader-opts"])
        // Paths and repeats are not names of imported files.
        try player.set(.renderUserShaders, to: ["a.glsl", "../b.glsl", ".hidden.glsl", "a.glsl", "c.metal"])
        #expect(player.value(of: .renderUserShaders) == ["a.glsl", "c.metal"])
        try player.set(.renderUserShaderOpts, to: ["gain": .double(2), "bad": .bool(true), "mode": .string("fast")])
        #expect(player.value(of: .renderUserShaderOpts).keys == ["gain", "mode"])
    }

    @Test("Imports copy files in; the list registers their nodes in its order, after modules' at each hook", .requiresMetal4)
    func importAndOrder() async throws {
        #expect(try module.importShader(from: file("invert.glsl", Self.invert)) == "invert.glsl")
        #expect(try module.importShader(from: file("sharpen.metal", Self.sharpen)) == "sharpen.metal")
        #expect(try module.names() == ["invert.glsl", "sharpen.metal"])
        #expect(throws: (any Error).self) { try module.importShader(from: file("notes.txt", "x")) }
        #expect(throws: (any Error).self) { try module.importShader(from: file("broken.glsl", "no directives")) }

        try player.set(.renderUserShaders, to: ["sharpen.metal", "invert.glsl"])
        await module.settle()
        #expect(nodes.map(\.descriptor.id) == ["sharpen.metal#0@MAIN", "sharpen.metal#0@SCALED", "invert.glsl#0@MAIN"])
        #expect(nodes.map(\.descriptor.userOrder) == [0, 0, 1])
        #expect(nodes.map(\.descriptor.userShader) == ["sharpen.metal", "sharpen.metal", "invert.glsl"])
        #expect(module.failures.isEmpty)

        try player.set(.renderUserShaders, to: ["invert.glsl", "sharpen.metal"])
        await module.settle()
        #expect(nodes.map(\.descriptor.userOrder) == [0, 1, 1])

        try player.set(.renderUserShaders, to: [])
        await module.settle()
        #expect(registrar.renderNodes.isEmpty)
    }

    @Test("A uniform parameter keeps the nodes; a DEFINE one compiles new ones", .requiresMetal4)
    func parameterChanges() async throws {
        _ = try module.importShader(from: file("invert.glsl", Self.invert))
        try player.set(.renderUserShaders, to: ["invert.glsl"])
        await module.settle()
        let first = try #require(nodes.first)
        #expect(first.descriptor.properties == ["render.user-shader-opts"])

        try player.set(.renderUserShaderOpts, to: ["strength": .double(0.5)])
        await module.settle()
        #expect(nodes.first === first)

        try player.set(.renderUserShaderOpts, to: ["strength": .double(0.5), "taps": .int(4)])
        await module.settle()
        #expect(nodes.count == 1)
        #expect(nodes.first !== first)
    }

    /// The DEFINE changes while the first build compiles, before the shader was ever parsed.
    @Test("A compiled-in parameter set during a build compiles again", .requiresMetal4)
    func parameterDuringBuild() async throws {
        _ = try module.importShader(from: file("invert.glsl", Self.invert))
        try player.set(.renderUserShaders, to: ["invert.glsl"])
        try player.set(.renderUserShaderOpts, to: ["taps": .int(4)])
        await module.settle()
        #expect(nodes.count == 1)
        #expect(nodes.first?.compiledValues["taps"] == 4)
    }

    @Test("Quick changes end with the last list's nodes", .requiresMetal4)
    func quickChanges() async throws {
        _ = try module.importShader(from: file("invert.glsl", Self.invert))
        _ = try module.importShader(from: file("sharpen.metal", Self.sharpen))
        try player.set(.renderUserShaders, to: ["invert.glsl"])
        try player.set(.renderUserShaders, to: ["sharpen.metal", "invert.glsl"])
        try player.set(.renderUserShaders, to: ["sharpen.metal"])
        await module.settle()
        #expect(nodes.map(\.descriptor.id) == ["sharpen.metal#0@MAIN", "sharpen.metal#0@SCALED"])
    }

    @Test("Deactivated during a build, it registers nothing")
    func deactivatedDuringBuild() async throws {
        _ = try module.importShader(from: file("invert.glsl", Self.invert))
        try player.set(.renderUserShaders, to: ["invert.glsl"])
        module.deactivate()
        try await Task.sleep(for: .milliseconds(500))
        #expect(registrar.renderNodes.isEmpty)
    }

    @Test("A shader that fails is left out with its reason; the others run", .requiresMetal4)
    func failures() async throws {
        _ = try module.importShader(from: file("invert.glsl", Self.invert))
        _ = try module.importShader(from: file("bad.glsl", "//!HOOK MAIN\nvec4 hook() { return nothing; }"))
        try player.set(.renderUserShaders, to: ["bad.glsl", "missing.glsl", "invert.glsl"])
        await module.settle()
        #expect(nodes.map(\.descriptor.id) == ["invert.glsl#0@MAIN"])
        #expect(nodes.first?.descriptor.userOrder == 2)
        #expect(module.failures["bad.glsl"]?.contains("nothing") == true)
        #expect(module.failures["missing.glsl"] == "missing.glsl is not imported")
    }

    @Test("A repeated HOOK registers its pass once; clearing the list removes it", .requiresMetal4)
    func repeatedHook() async throws {
        _ = try module.importShader(from: file("twice.glsl", "//!HOOK MAIN\n\(Self.passThrough)"))
        try player.set(.renderUserShaders, to: ["twice.glsl"])
        await module.settle()
        #expect(nodes.map(\.descriptor.id) == ["twice.glsl#0@MAIN"])
        #expect(module.failures.isEmpty)

        try player.set(.renderUserShaders, to: [])
        await module.settle()
        #expect(registrar.renderNodes.isEmpty)
    }

    @Test("A shader with a node id another node holds is left out whole; the others run", .requiresMetal4)
    func heldNodeID() async throws {
        let holder = MockShaderNode("sharpen.metal#0@SCALED")
        try registrar.register(holder)
        _ = try module.importShader(from: file("invert.glsl", Self.invert))
        _ = try module.importShader(from: file("sharpen.metal", Self.sharpen))
        try player.set(.renderUserShaders, to: ["sharpen.metal", "invert.glsl"])
        await module.settle()
        #expect(nodes.map(\.descriptor.id) == ["invert.glsl#0@MAIN"])
        #expect(module.failures["sharpen.metal"] == "node sharpen.metal#0@SCALED is already registered")

        registrar.unregister(holder)
        try player.set(.renderUserShaders, to: [])
        await module.settle()
        #expect(registrar.renderNodes.isEmpty)
    }

    @Test("Re-importing a file of the same name rebuilds its nodes; removing it leaves it out", .requiresMetal4)
    func reimportAndRemove() async throws {
        _ = try module.importShader(from: file("invert.glsl", Self.invert))
        try player.set(.renderUserShaders, to: ["invert.glsl"])
        await module.settle()
        let first = try #require(nodes.first)
        _ = try module.importShader(from: file("invert.glsl", Self.invert.replacingOccurrences(of: "HOOK MAIN", with: "HOOK OUTPUT")))
        await module.settle()
        #expect(nodes.map(\.descriptor.placement) == [.display(.output)])
        #expect(nodes.first !== first)

        try module.remove("invert.glsl")
        await module.settle()
        #expect(nodes.isEmpty)
        #expect(try module.names().isEmpty)
    }

    @Test("Files list their HOOKs once each and their PARAMs as node parameters")
    func listedFiles() throws {
        _ = try module.importShader(from: file("invert.glsl", Self.invert))
        _ = try module.importShader(from: file("sharpen.metal", Self.sharpen))
        _ = try module.importShader(from: file("twice.glsl", "\(Self.passThrough)\n//!HOOK LUMA\n\(Self.passThrough)\n\(Self.passThrough)"))
        let files = try module.files()
        #expect(files.map(\.name) == ["invert.glsl", "sharpen.metal", "twice.glsl"])
        #expect(files.map(\.tags) == [["MAIN"], ["MAIN", "SCALED"], ["MAIN", "LUMA"]])
        let parameters = try #require(files.first?.parameters)
        #expect(parameters.map(\.name) == ["strength", "taps"])
        #expect(parameters.first?.defaultValue == .double(1))
        #expect(files[1].parameters.isEmpty)

        // Parsed again only once written again.
        _ = try module.importShader(from: file("invert.glsl", Self.invert.replacingOccurrences(of: "HOOK MAIN", with: "HOOK OUTPUT")))
        #expect(try module.files().first?.tags == ["OUTPUT"])
        #expect(try module.files().first?.tags == ["OUTPUT"])
    }

    /// The Processing page's list, the only way to import: through it, as the settings window does.
    @Test("Registers the list of render.user-shaders for the settings window")
    func fileList() throws {
        let module = UserShadersModule(cacheDirectory: nil)
        let ui = RecordingUIRegistry()
        try module.activate(ModuleContext(
            components: registrar,
            vocabulary: RecordingComponentRegistrar().vocabulary,
            player: player,
            registries: [registrar.storage, ui]
        ))
        let list = try #require(ui.fileLists.first)
        #expect(list.property == "render.user-shaders")
        #expect(list.fileExtensions == ["glsl", "metal"])
        #expect(try list.importFile(file("invert.glsl", Self.invert)) == "invert.glsl")
        #expect(throws: UserShaderParseError.self) { try list.importFile(file("broken.glsl", "no directives")) }
        #expect(try list.files().map(\.name) == ["invert.glsl"])
        try list.remove("invert.glsl")
        #expect(try list.files().isEmpty)
        #expect(list.problems().isEmpty)
        module.deactivate()
    }

    /// Without `//!MINIMUM`／`//!MAXIMUM` a number spans its GLSL type: finite and within `Int`, as entries need.
    @Test("PARAMs pass the node parameter checks, bounded or not")
    func parametersPassTheNodeTypeChecks() throws {
        let source = """
        //!PARAM gain
        //!TYPE float
        0.5
        //!PARAM offset
        //!TYPE int
        -3
        //!PARAM count
        //!TYPE CONSTANT uint
        7
        //!PARAM mode
        //!TYPE ENUM int
        fast
        quality
        //!HOOK MAIN
        //!BIND HOOKED
        vec4 hook() { return HOOKED_tex(HOOKED_pos) * gain; }
        """
        _ = try module.importShader(from: file("bounds.glsl", source))
        _ = try module.importShader(from: file("invert.glsl", Self.invert))
        for name in ["bounds.glsl", "invert.glsl"] {
            let type = try ParametersOnly(parameters: #require(module.files().first { $0.name == name }).parameters)
            #expect(type.parameterProblem == nil, "\(name)")
        }
    }

    @Test("Deactivated, it builds nothing more")
    func deactivation() throws {
        _ = try module.importShader(from: file("invert.glsl", Self.invert))
        module.deactivate()
        #expect(try module.names().isEmpty)
        #expect(registrar.renderNodes.isEmpty)
    }
}

/// A node type with `parameters`, to check them as the registry checks a type's.
private struct ParametersOnly: NodeType {
    let parameters: [NodeParameter]
    var id: String { "user-shader" }
    var title: LocalizedStringResource { "User shader" }
    var runtime: RuntimeID { RuntimeID("metal4") }

    func make(_ arguments: [String: PropertyValue]) throws -> [any RenderNode] {
        []
    }
}

/// The views, importers, and file lists a module registers through `ModuleContext.ui`.
@MainActor
private final class RecordingUIRegistry: UIRegistry {
    private(set) var fileLists: [ModuleFileList] = []

    func register(_ placement: UIPlacement, name: String, title: String, view: @escaping @MainActor () -> AnyView) {}

    func register(_ importer: NodeFileImporter) {}

    func register(_ list: ModuleFileList) {
        fileLists.append(list)
    }
}
