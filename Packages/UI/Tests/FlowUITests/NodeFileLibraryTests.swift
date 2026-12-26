@testable import FlowUI
import AppKit
import FlowController
import FlowModuleUI
import FlowPlayerAPI
import FlowSettings
import Foundation
import SwiftUI
import Testing

/// The Processing page imports and deletes user shaders through the module's `ModuleFileList`, with their entries in
/// `render.display-nodes`.
@MainActor
final class NodeFileLibraryTests {
    static let strength = NodeParameter(name: "strength", title: "Strength", kind: .number(0...1, isInteger: false), defaultValue: .double(0.5))
    static let mode = NodeParameter(name: "mode", title: "Mode", kind: .choice(["fast", "best"]), defaultValue: .string("fast"))

    let directory = URL.temporaryDirectory.appending(path: "FlowNodeFileLibraryTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    let controller = PlayerController(vocabulary: .flowUI)
    lazy var settings = SettingsFile(directory: directory, sink: controller)
    var fileURL: URL { directory.appending(path: "settings.json") }
    /// The module's files, by name.
    var files: [ModuleFileList.File] = [
        file("a.glsl", tags: ["MAIN"], parameters: [strength, mode]),
        file("b.metal", tags: ["LUMA", "CHROMA"], parameters: [strength]),
        file("c.glsl", tags: ["OUTPUT"]),
    ]
    var offersList = true
    /// What the list's `directory` returns; `nil` throws.
    var shaderDirectory: URL? = URL(filePath: "/tmp/shaders", directoryHint: .isDirectory)

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    static func file(_ name: String, tags: [String] = [], parameters: [NodeParameter] = []) -> ModuleFileList.File {
        ModuleFileList.File(name: name, nodeType: "user-shader." + name, tags: tags, parameters: parameters)
    }

    /// A list that imports a URL by its file name, failing for `bad.glsl`.
    var list: ModuleFileList {
        ModuleFileList(
            fileExtensions: ["glsl", "metal"],
            files: { [unowned self] in files.sorted { $0.name < $1.name } },
            importFile: { [unowned self] url in
                let name = url.lastPathComponent
                guard name != "bad.glsl" else { throw CocoaError(.fileReadCorruptFile) }
                files.removeAll { $0.name == name }
                files.append(Self.file(name, tags: ["MAIN"]))
                return name
            },
            remove: { [unowned self] name in files.removeAll { $0.name == name } },
            directory: { [unowned self] in
                guard let shaderDirectory else { throw CocoaError(.fileNoSuchFile) }
                return shaderDirectory
            }
        )
    }

    /// The library of an editor of `entries`, `render.display-nodes` in settings.json.
    func start(_ entries: String = "[]") throws -> NodeFileLibrary {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try #"{"render.display-nodes": \#(entries)}"#.write(to: fileURL, atomically: true, encoding: .utf8)
        settings.start()
        let model = SettingsModel(settings: settings, player: controller)
        let library = NodeFileLibrary(editor: NodeListEditor(model: model, graph: .display)) { [unowned self] in
            offersList ? list : nil
        }
        library.reload()
        return library
    }

    /// `render.display-nodes` in the player.
    var playerEntries: [PropertyObject] {
        controller.value(of: .renderDisplayNodes)
    }

    /// The types of the entries in the player, in order.
    var playerTypes: [String] {
        playerEntries.compactMap { String(propertyValue: $0["type"] ?? .null) }
    }

    /// The same file again is another entry, with its parameters' defaults.
    @Test func addAppendsAnEntryOfTheFile() throws {
        let library = try start(#"[{"type": "user-shader.a.glsl", "mode": "best"}, {"type": "x"}]"#)
        try library.add(#require(library.file(ofType: "user-shader.a.glsl")))
        #expect(playerTypes == ["user-shader.a.glsl", "x", "user-shader.a.glsl"])
        #expect(playerEntries.last == [
            "type": .string("user-shader.a.glsl"), "bypass": .bool(false), "strength": .double(0.5), "mode": .string("fast"),
        ])
        #expect(library.editor.selection == 2)
    }

    /// Dropped or opened files the list takes are imported and added after the others, and the last one selected.
    @Test func importAddsTheImportedFiles() throws {
        let library = try start(#"[{"type": "user-shader.a.glsl"}]"#)
        library.importFiles([URL(filePath: "/tmp/d.glsl"), URL(filePath: "/tmp/notes.txt"), URL(filePath: "/tmp/e.METAL"), URL(filePath: "/tmp/a.glsl")])
        #expect(playerTypes == ["user-shader.a.glsl", "user-shader.d.glsl", "user-shader.e.METAL"], "Imported again, a.glsl keeps its entry")
        #expect(library.files.map(\.name) == ["a.glsl", "b.metal", "c.glsl", "d.glsl", "e.METAL"])
        #expect(library.editor.selection == 0)
        #expect(!library.accepts(URL(filePath: "/tmp/notes.txt")))
        #expect(try !library.accepts(#require(URL(string: "https://example.com/x.glsl"))), "A web link is not downloaded")
    }

    /// The files before the failure stay imported and added.
    @Test func failedImportExplainsWhy() throws {
        let library = try start()
        library.importFiles([URL(filePath: "/tmp/d.glsl"), URL(filePath: "/tmp/bad.glsl"), URL(filePath: "/tmp/e.glsl")])
        #expect(library.editor.model.errorMessage != nil)
        #expect(playerTypes == ["user-shader.d.glsl"])
        #expect(library.files.map(\.name) == ["a.glsl", "b.metal", "c.glsl", "d.glsl"])
    }

    /// Asks first; the selection stays on its row.
    @Test func removeDeletesTheFileAndItsEntries() throws {
        let library = try start(#"[{"type": "user-shader.a.glsl"}, {"type": "user-shader.c.glsl"}, {"type": "user-shader.a.glsl"}]"#)
        let file = try #require(library.file(ofType: "user-shader.a.glsl"))
        library.editor.selection = 1
        library.pendingRemoval = file
        #expect(library.isConfirmingRemoval)
        library.isConfirmingRemoval = false
        #expect(library.pendingRemoval == nil, "Cancelled")
        #expect(library.files.contains(file))
        library.remove(file)
        #expect(library.files.map(\.name) == ["b.metal", "c.glsl"])
        #expect(playerTypes == ["user-shader.c.glsl"])
        #expect(library.editor.selection == 0)
    }

    /// Removing an entry keeps the file, to add again.
    @Test func removingAnEntryKeepsItsFile() throws {
        let library = try start(#"[{"type": "user-shader.a.glsl"}]"#)
        library.editor.remove(at: 0)
        #expect(playerEntries.isEmpty)
        #expect(library.files.contains { $0.name == "a.glsl" })
    }

    /// Show in Finder selects the selected entry's file, else opens the module's folder; one it cannot make says why.
    @Test func finderShowsTheSelectedFileOrTheFolder() throws {
        let library = try start(#"[{"type": "user-shader.a.glsl"}, {"type": "x"}]"#)
        let folder = try #require(shaderDirectory)
        #expect(library.finderTarget()?.url == folder)
        library.editor.selection = 0
        #expect(try #require(library.finderTarget()) == (folder.appending(path: "a.glsl"), true))
        library.editor.selection = 1
        #expect(library.finderTarget()?.isFile == false, "Not a file's")
        #expect(library.editor.model.errorMessage == nil)
        shaderDirectory = nil
        #expect(library.finderTarget() == nil)
        #expect(library.editor.model.errorMessage != nil)
    }

    /// No file is imported or deleted for a list that cannot take or drop its entries.
    @Test func nothingChangesWhileTheListIsInvalid() throws {
        let library = try start(#"[{"typ": "user-shader.a.glsl"}]"#)
        library.importFiles([URL(filePath: "/tmp/d.glsl")])
        try library.remove(#require(library.file(ofType: "user-shader.a.glsl")))
        #expect(files.map(\.name) == ["a.glsl", "b.metal", "c.glsl"])
    }

    @Test func noFilesWithoutTheModule() throws {
        let library = try start()
        offersList = false
        library.reload()
        #expect(library.list == nil)
        #expect(library.files.isEmpty)
    }

    @Test func searchFindsUserShaders() throws {
        let library = try start()
        let catalog = ModuleViewTests.Catalog()
        let search = SettingsSearch(model: library.editor.model, catalog: catalog, locale: Locale(identifier: "zh-Hant"))
        #expect(search.results(for: "使用者 shader", in: [.processing]) == [])
        catalog.fileLists = [list]
        #expect(search.results(for: "使用者 shader", in: [.processing])?.first?.matches == ["使用者 shader"])
    }

    /// Rows of imported files, with tags and parameters, and the folded files lay out.
    @Test func rowsLayOut() throws {
        let library = try start(#"[{"type": "user-shader.a.glsl"}, {"type": "gone"}]"#)
        controller.publish(.renderNodeTypes, [
            PlayerNodeType(id: "user-shader.a.glsl", title: "a.glsl", runtime: "metal4", graph: .display, parameters: [Self.strength, Self.mode]),
        ])
        library.editor.selection = 0
        let section = NodeListSection(editor: library.editor, catalog: nil, library: library)
        let host = NSHostingView(rootView: Form { section }.formStyle(.grouped))
        host.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.height > 0)
    }
}
