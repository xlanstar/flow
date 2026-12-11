@testable import FlowUserShaders
import FlowMetal
import FlowModuleAPI
import FlowModuleUI
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import SwiftUI
import Testing

/// The module: each imported file a Display node type of `render.display-nodes`, and its instances' nodes
/// (docs/architecture/modules.md#usershaders).
@MainActor
@Suite("User shaders module")
final class UserShadersModuleTests {
    let registrar = RecordingComponentRegistrar()
    let module = UserShadersModule(cacheDirectory: nil)
    let files = FileManager.default.temporaryDirectory.appending(path: "FlowUserShaderFiles-\(UUID())", directoryHint: .isDirectory)

    init() throws {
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

    var types: [UserShaderType] { registrar.nodeTypes.compactMap { $0 as? UserShaderType } }

    func type(_ name: String) throws -> UserShaderType {
        try #require(types.first { $0.name == name })
    }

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

    @Test("Registers no property: instances are entries of render.display-nodes")
    func noProperties() {
        #expect(registrar.vocabulary.properties.isEmpty)
    }

    @Test("Each import registers a Display type of the file, again for a file replaced; removing it unregisters")
    func importRegistersTypes() throws {
        #expect(try module.importShader(from: file("invert.glsl", Self.invert)) == "invert.glsl")
        #expect(try module.importShader(from: file("sharpen.metal", Self.sharpen)) == "sharpen.metal")
        #expect(throws: (any Error).self) { try module.importShader(from: file("notes.txt", "x")) }
        #expect(throws: (any Error).self) { try module.importShader(from: file("broken.glsl", "no directives")) }
        #expect(try module.names() == ["invert.glsl", "sharpen.metal"])
        #expect(types.map(\.id) == ["user-shader.invert.glsl", "user-shader.sharpen.metal"])
        let invert = try type("invert.glsl")
        #expect(invert.graph == .display && invert.runtime == RuntimeID("metal4"))
        #expect(String(localized: invert.title) == "invert.glsl")
        #expect(invert.parameters.map(\.name) == ["strength", "taps"])
        #expect(invert.parameters.first?.defaultValue == .double(1))

        _ = try module.importShader(from: file("invert.glsl", Self.invert.replacingOccurrences(of: "HOOK MAIN", with: "HOOK OUTPUT")))
        #expect(types.map(\.id) == ["user-shader.sharpen.metal", "user-shader.invert.glsl"], "Registered again")
        #expect(try type("invert.glsl").shader?.passes.first?.hooks == ["OUTPUT"])

        try module.remove("invert.glsl")
        #expect(types.map(\.id) == ["user-shader.sharpen.metal"])
        #expect(try module.names() == ["sharpen.metal"])
    }

    /// Files already imported: a module that starts compiles nothing and parses them off the main actor.
    @Test("Started, it registers a type per imported file; one it cannot run fails make with why")
    func activationRegistersTheImportedFiles() async throws {
        let directory = try registrar.storage.directory()
        try Data(Self.invert.utf8).write(to: directory.appending(path: "invert.glsl"))
        try Data("no directives".utf8).write(to: directory.appending(path: "broken.glsl"))
        try Data("//!PARAM type\n//!TYPE float\n1.0\n\(Self.passThrough)".utf8).write(to: directory.appending(path: "typed.glsl"))
        let other = RecordingComponentRegistrar(storage: registrar.storage)
        let module = UserShadersModule(cacheDirectory: nil)
        try module.activate(other.context)
        await module.settle()
        #expect(other.nodeTypes.map(\.id) == ["user-shader.broken.glsl", "user-shader.invert.glsl", "user-shader.typed.glsl"])
        #expect(other.nodeTypes.map(\.parameters.count) == [0, 2, 0])
        #expect(other.nodeTypes.allSatisfy { $0.graph == .display })
        let broken = try #require(other.nodeTypes.first)
        #expect(throws: UserShaderBuildError.unusable(String(describing: UserShaderParseError(line: 1, reason: .noDirectives)))) {
            try broken.make([:])
        }
        #expect(throws: UserShaderBuildError.unusable("Node type user-shader.typed.glsl has a parameter named type or bypass")) {
            try other.nodeTypes[2].make([:])
        }
        module.deactivate()
    }

    @Test("Stopped while parsing, it registers nothing")
    func deactivatedWhileParsing() async throws {
        try Data(Self.invert.utf8).write(to: registrar.storage.directory().appending(path: "invert.glsl"))
        let other = RecordingComponentRegistrar(storage: registrar.storage)
        let module = UserShadersModule(cacheDirectory: nil)
        try module.activate(other.context)
        module.deactivate()
        try await Task.sleep(for: .milliseconds(200))
        #expect(other.nodeTypes.isEmpty)
    }

    /// A file written in place, e.g. in the Finder: the editor's listing parses it again, off the main actor.
    @Test("Listing parses again a file written since, and drops the type of one gone")
    func listingFollowsTheFolder() async throws {
        await module.settle()
        _ = try module.importShader(from: file("invert.glsl", Self.invert))
        let directory = try registrar.storage.directory()
        let url = directory.appending(path: "invert.glsl")
        try Data(Self.passThrough.utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(10)], ofItemAtPath: url.path)
        try Data(Self.passThrough.utf8).write(to: directory.appending(path: "added.glsl"))
        #expect(try module.files().map(\.name) == ["added.glsl", "invert.glsl"])
        #expect(try type("invert.glsl").parameters.count == 2, "Not parsed on the main actor")
        await module.settle()
        #expect(types.map(\.id) == ["user-shader.added.glsl", "user-shader.invert.glsl"])
        #expect(try type("invert.glsl").parameters.isEmpty, "Parsed again")
        let registered = try type("invert.glsl")
        _ = try module.files()
        await module.settle()
        #expect(try type("invert.glsl").shader == registered.shader && types.count == 2, "Unchanged, not registered again")
        try FileManager.default.removeItem(at: url)
        _ = try module.files()
        #expect(types.map(\.id) == ["user-shader.added.glsl"])
    }

    @Test("Each make compiles an instance's own nodes; update keeps them unless a DEFINE changes", .requiresMetal4)
    func makeAndUpdate() throws {
        _ = try module.importShader(from: file("invert.glsl", Self.invert))
        let type = try type("invert.glsl")
        let nodes = try type.make(["strength": .double(0.5), "taps": .int(2)])
        #expect(nodes.map(\.descriptor.id) == ["invert.glsl#0@MAIN"])
        #expect(nodes.map(\.descriptor.placement) == [.display(.main)])
        #expect(nodes.allSatisfy { $0.descriptor.properties.isEmpty && $0.descriptor.userShader == nil && $0.descriptor.userOrder == nil })
        let other = try type.make(["strength": .double(0.5), "taps": .int(2)])
        #expect(other.first !== nodes.first, "Its own nodes, with their own storage")
        #expect(type.update(nodes, with: ["strength": .double(0.2), "taps": .int(2)]))
        #expect(!type.update(nodes, with: ["strength": .double(0.5), "taps": .int(4)]))
        let recompiled = try #require(type.make(["taps": .int(4)]).first as? UserShaderNode)
        #expect(recompiled.compiledValues == ["taps": 4])
    }

    @Test("A repeated HOOK makes its pass once", .requiresMetal4)
    func repeatedHook() throws {
        _ = try module.importShader(from: file("twice.glsl", "//!HOOK MAIN\n\(Self.passThrough)"))
        #expect(try type("twice.glsl").make([:]).map(\.descriptor.id) == ["twice.glsl#0@MAIN"])
    }

    @Test("A shader that fails to compile throws why from make", .requiresMetal4)
    func compileFailure() throws {
        _ = try module.importShader(from: file("bad.glsl", "//!HOOK MAIN\nvec4 hook() { return nothing; }"))
        #expect { try type("bad.glsl").make([:]) } throws: { "\($0)".contains("nothing") }
    }

    @Test("Files list their types, HOOKs once each, and PARAMs as node parameters")
    func listedFiles() throws {
        _ = try module.importShader(from: file("invert.glsl", Self.invert))
        _ = try module.importShader(from: file("sharpen.metal", Self.sharpen))
        _ = try module.importShader(from: file("twice.glsl", "\(Self.passThrough)\n//!HOOK LUMA\n\(Self.passThrough)\n\(Self.passThrough)"))
        let files = try module.files()
        #expect(files.map(\.name) == ["invert.glsl", "sharpen.metal", "twice.glsl"])
        #expect(files.map(\.nodeType) == ["user-shader.invert.glsl", "user-shader.sharpen.metal", "user-shader.twice.glsl"])
        #expect(files.map(\.tags) == [["MAIN"], ["MAIN", "SCALED"], ["MAIN", "LUMA"]])
        #expect(try files.first?.parameters == (type("invert.glsl").parameters))
        #expect(files[1].parameters.isEmpty)
    }

    /// The Processing page's list, the only way to import: through it, as the settings window does.
    @Test("Registers the list of its files for the settings window")
    func fileList() throws {
        let module = UserShadersModule(cacheDirectory: nil)
        let ui = RecordingUIRegistry()
        let other = RecordingComponentRegistrar()
        try module.activate(ModuleContext(
            components: other,
            vocabulary: other.vocabulary,
            player: other.context.player,
            registries: [other.storage, ui]
        ))
        let list = try #require(ui.fileLists.first)
        #expect(list.fileExtensions == ["glsl", "metal"])
        #expect(try list.importFile(file("invert.glsl", Self.invert)) == "invert.glsl")
        #expect(other.nodeTypes.map(\.id) == ["user-shader.invert.glsl"], "Registered on return")
        #expect(throws: UserShaderParseError.self) { try list.importFile(file("broken.glsl", "no directives")) }
        #expect(try list.files().map(\.name) == ["invert.glsl"])
        try list.remove("invert.glsl")
        #expect(try list.files().isEmpty)
        #expect(other.nodeTypes.isEmpty)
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
        // The registrar stops on a type whose parameters fail them.
        _ = try module.importShader(from: file("bounds.glsl", source))
        _ = try module.importShader(from: file("invert.glsl", Self.invert))
        #expect(types.map(\.parameters.count) == [4, 2])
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
