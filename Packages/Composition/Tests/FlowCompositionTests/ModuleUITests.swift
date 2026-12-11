@_spi(Benchmark) @testable import FlowComposition
import AppKit
import FlowEngine
import FlowModuleAPI
import FlowModuleHost
import FlowModuleUI
import FlowPlayerAPI
import Foundation
import SwiftUI
import Synchronization
import Testing

/// Registers a SwiftUI panel and an `NSView` tab, as a module from a C ABI would hand one over.
private final class PanelModule: FlowModule {
    static let id = "test.panel"
    static let name = "Panel"
    @MainActor static var nsViewsMade = 0
    init() {}

    func activate(_ context: ModuleContext) throws {
        let ui = try context.ui
        try ui.register(.settingsPanel, name: "options", title: "Options") { Text(verbatim: "Options") }
        try ui.register(.tab, name: "native", title: "Native", nsView: {
            Self.nsViewsMade += 1
            return NSView()
        })
    }

    func deactivate() {}
}

/// Registers a menu, after `PanelModule` in the module list.
private final class MenuModule: FlowModule {
    static let id = "test.menu"
    static let name = "Menu"
    init() {}

    func activate(_ context: ModuleContext) throws {
        try context.ui.register(.menu, name: "actions", title: "Actions") { Text(verbatim: "Actions") }
    }

    func deactivate() {}
}

/// A node type whose `script` parameter takes the files in `scripts`, kept in memory as `NodeType.files(for:)` asks.
private final class ScriptType: NodeType {
    let scripts = Mutex<[String]>([])
    let id = "script"
    let title: LocalizedStringResource = "Script"
    let runtime = RuntimeID("mock-frame")
    let parameters = [NodeParameter(name: "script", title: "Script", kind: .file(extensions: ["vpy"]), defaultValue: .string(""))]

    func make(_ arguments: [String: PropertyValue]) throws -> [any RenderNode] {
        []
    }

    func files(for parameter: String) -> [String] {
        scripts.withLock(\.self)
    }
}

/// Offers `ScriptType` and imports its scripts by copying them into its storage, made on the first import, as a
/// VapourSynth module would.
private final class ScriptModule: FlowModule {
    static let id = "test.script"
    static let name = "Script"
    /// The last activation's, for a test to change its files as the module's tab would.
    @MainActor static var type: ScriptType?
    init() {}

    func activate(_ context: ModuleContext) throws {
        let storage = try context.storage
        let type = ScriptType()
        Self.type = type
        try context.components.register(type)
        try context.ui.register(NodeFileImporter(nodeType: "script", parameter: "script") { url in
            let name = url.lastPathComponent
            try FileManager.default.copyItem(at: url, to: storage.directory().appending(path: name))
            type.scripts.withLock { $0.append(name) }
            return name
        })
    }

    func deactivate() {}
}

/// Module views through `ModuleContext.ui` (docs/architecture/modules.md#module-ui): made only when shown, revoked with
/// the module.
@MainActor
@Suite(.serialized)
struct ModuleUITests {
    func player(_ modules: [ModuleEntry] = [ModuleEntry(PanelModule.self)]) throws -> FlowPlayer {
        try FlowPlayer(
            modules: modules,
            external: [],
            safeMode: false,
            vocabulary: FrontendVocabulary(),
            configuration: EngineConfiguration(),
            required: [],
            settingsDirectory: nil
        )
    }

    @Test func vapourSynthShowsItsPageAndSetting() async throws {
        let player = try player(FlowModules.all.filter { $0.id == "dev.lanstar.flow.vapoursynth" })
        let page = try #require(player.moduleViews.views(at: .tab).first)
        #expect(player.moduleViews.views.map(\.id) == ["dev.lanstar.flow.vapoursynth/settings"])
        #expect(page.title == "VapourSynth")
        #expect(player.api.properties.contains { $0.name == "vapoursynth.path" && $0.isSavable })
        let host = NSHostingView(rootView: page.makeView())
        host.layoutSubtreeIfNeeded()
        await player.shutdown()
    }

    @Test func registeredViewsFollowTheModule() async throws {
        PanelModule.nsViewsMade = 0
        let player = try player()
        let catalog = player.moduleViews
        #expect(catalog.views.map(\.id) == ["test.panel/options", "test.panel/native"])
        #expect(catalog.views(at: .settingsPanel).map(\.title) == ["Options"])
        #expect(PanelModule.nsViewsMade == 0, "Made only when shown")

        // Shown as SwiftUI shows it: the wrapped NSView is made then.
        let native = try #require(catalog.views(at: .tab).first)
        let host = NSHostingView(rootView: native.makeView())
        host.layoutSubtreeIfNeeded()
        #expect(PanelModule.nsViewsMade == 1)

        try player.api.set(.modulesDisabled, to: [PanelModule.id])
        #expect(catalog.views.isEmpty, "Revoked with the module")
        try player.api.set(.modulesDisabled, to: [])
        #expect(catalog.views.count == 2)
        await player.shutdown()
    }

    @Test func reenabledModuleViewsReturnToTheirPlace() async throws {
        let player = try player([ModuleEntry(PanelModule.self), ModuleEntry(MenuModule.self)])
        let catalog = player.moduleViews
        let ids = ["test.panel/options", "test.panel/native", "test.menu/actions"]
        #expect(catalog.views.map(\.id) == ids)
        try player.api.set(.modulesDisabled, to: [PanelModule.id])
        try player.api.set(.modulesDisabled, to: [])
        #expect(catalog.views.map(\.id) == ids, "In module preference order, as components are")
        await player.shutdown()
    }

    /// An import through the catalog lists the file in `render.node-types` at once, as does a change the module reports
    /// (`nodeFilesChanged()`, e.g. its tab removed a file); the importer goes with its module.
    @Test func importedFilesRefreshNodeTypes() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ModuleUITests-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let player = try FlowPlayer(
            modules: [ModuleEntry(ScriptModule.self)],
            external: [],
            safeMode: false,
            vocabulary: FrontendVocabulary(),
            configuration: EngineConfiguration(),
            required: [],
            settingsDirectory: nil,
            moduleStorageDirectory: root
        )
        let catalog = player.moduleViews
        let importer = try #require(catalog.fileImporter(nodeType: "script", parameter: "script"))
        #expect(player.api.value(of: .renderNodeTypes).map(\.files) == [["script": []]])
        #expect(!FileManager.default.fileExists(atPath: root.path(percentEncoded: false)), "Storage made on the first import")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appending(path: "a.vpy")
        try Data().write(to: source)
        #expect(try importer.importFile(source) == "a.vpy")
        #expect(player.api.value(of: .renderNodeTypes).map(\.files) == [["script": ["a.vpy"]]])
        ScriptModule.type?.scripts.withLock { $0.removeAll() }
        #expect(player.api.value(of: .renderNodeTypes).map(\.files) == [["script": ["a.vpy"]]], "Listed as last published")
        catalog.nodeFilesChanged()
        #expect(player.api.value(of: .renderNodeTypes).map(\.files) == [["script": []]])
        try player.api.set(.modulesDisabled, to: [ScriptModule.id])
        #expect(catalog.fileImporters.isEmpty, "Revoked with the module")
        await player.shutdown()
    }

    @Test func duplicateImportersAreRejected() throws {
        let store = ModuleViewStore { [] }
        let registrar = store.makeRegistrar(owner: "m")
        let importer = NodeFileImporter(nodeType: "t", parameter: "p") { $0.lastPathComponent }
        try registrar.register(importer)
        #expect(throws: RegistrationError.duplicate("t.p")) { try registrar.register(importer) }
        registrar.revoke()
        #expect(store.fileImporters.isEmpty)
        #expect(throws: RegistrationError.revoked) { try registrar.register(importer) }
    }

    @Test func duplicateFileListsAreRejected() throws {
        let store = ModuleViewStore { [] }
        let registrar = store.makeRegistrar(owner: "m")
        let list = ModuleFileList(fileExtensions: [], files: { [] }, importFile: { $0.lastPathComponent }, remove: { _ in })
        try registrar.register(list)
        #expect(store.fileLists.count == 1)
        #expect(throws: RegistrationError.duplicate("m")) { try registrar.register(list) }
        registrar.revoke()
        #expect(store.fileLists.isEmpty)
        #expect(throws: RegistrationError.revoked) { try registrar.register(list) }
    }

    /// The Processing page imports user shaders through the module's list; it goes with the module.
    @Test func userShadersOfferTheirList() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ModuleUITests-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let player = try FlowPlayer(
            modules: FlowModules.all.filter { $0.id == "dev.lanstar.flow.user-shaders" },
            external: [],
            safeMode: false,
            vocabulary: FrontendVocabulary(),
            configuration: EngineConfiguration(),
            required: [],
            settingsDirectory: nil,
            moduleStorageDirectory: root
        )
        let list = try #require(player.moduleViews.fileLists.first)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appending(path: "copy.glsl")
        try Data("//!HOOK MAIN\n//!BIND HOOKED\nvec4 hook() { return HOOKED_tex(HOOKED_pos); }\n".utf8).write(to: source)
        #expect(try list.importFile(source) == "copy.glsl")
        #expect(try list.files() == [ModuleFileList.File(name: "copy.glsl", nodeType: "user-shader.copy.glsl", tags: ["MAIN"])])
        #expect(player.api.value(of: .renderNodeTypes).map(\.id) == ["user-shader.copy.glsl"], "Listed on return")
        try player.api.set(.modulesDisabled, to: ["dev.lanstar.flow.user-shaders"])
        #expect(player.moduleViews.fileLists.isEmpty, "Revoked with the module")
        await player.shutdown()
    }

    @Test func duplicateNamesAreRejected() throws {
        let store = ModuleViewStore { [] }
        let registrar = store.makeRegistrar(owner: "m")
        try registrar.register(.menu, name: "a", title: "A") { AnyView(EmptyView()) }
        #expect(throws: RegistrationError.duplicate("m/a")) { try registrar.register(.menu, name: "a", title: "A") { AnyView(EmptyView()) } }
        registrar.revoke()
        #expect(store.views.isEmpty)
        #expect(throws: RegistrationError.revoked) { try registrar.register(.menu, name: "b", title: "B") { AnyView(EmptyView()) } }
    }
}
