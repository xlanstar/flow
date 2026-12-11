@testable import FlowUI
import AppKit
import FlowController
import FlowModuleUI
import FlowPlayerAPI
import FlowSettings
import Foundation
import SwiftUI
import Testing

/// The Processing page's User Shaders section edits the entries of `render.display-nodes` of imported files in
/// settings.json, and imports and removes files through the module's `ModuleFileList`.
@MainActor
final class UserShaderEditorTests {
    static let strength = NodeParameter(name: "strength", title: "Strength", kind: .number(0...1, isInteger: false), defaultValue: .double(0.5))
    static let mode = NodeParameter(name: "mode", title: "Mode", kind: .choice(["fast", "best"]), defaultValue: .string("fast"))
    /// A `//!PARAM` without bounds: a float's finite values.
    static let gain = NodeParameter(
        name: "gain", title: "Gain", kind: .number(-Double(Float.greatestFiniteMagnitude)...Double(Float.greatestFiniteMagnitude), isInteger: false),
        defaultValue: .double(1)
    )
    static let taps = NodeParameter(name: "taps", title: "Taps", kind: .number(Double(Int32.min)...Double(Int32.max), isInteger: true), defaultValue: .int(2))

    let directory = URL.temporaryDirectory.appending(path: "FlowUserShaderEditorTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    let controller = PlayerController(vocabulary: .flowUI)
    lazy var settings = SettingsFile(directory: directory, sink: controller)
    var fileURL: URL { directory.appending(path: "settings.json") }
    /// The module's files, by name.
    var files: [ModuleFileList.File] = [
        file("a.glsl", tags: ["MAIN"], parameters: [strength, mode]),
        file("b.metal", tags: ["LUMA", "CHROMA"], parameters: [strength, gain, taps]),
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

    /// An editor of `entries`, `render.display-nodes` in settings.json, with `types` offered.
    func start(_ entries: String = "[]", types: [PlayerNodeType] = []) throws -> UserShaderEditor {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try #"{"render.display-nodes": \#(entries)}"#.write(to: fileURL, atomically: true, encoding: .utf8)
        controller.publish(.renderNodeTypes, types)
        settings.start()
        let editor = UserShaderEditor(model: SettingsModel(settings: settings, player: controller)) { [unowned self] in
            offersList ? list : nil
        }
        editor.reload()
        return editor
    }

    /// `render.display-nodes` in the player.
    var playerEntries: [PropertyObject] {
        controller.value(of: .renderDisplayNodes)
    }

    /// The types of the entries in the player, in order.
    var playerTypes: [String] {
        playerEntries.compactMap { String(propertyValue: $0["type"] ?? .null) }
    }

    @Test func rowsListCheckedInOrderThenTheOthersByName() throws {
        let module = PlayerNodeType(id: "blur", title: "Blur", runtime: "metal4", graph: .display)
        let editor = try start(
            #"[{"type": "user-shader.c.glsl"}, {"type": "blur"}, {"type": "gone"}, {"type": "user-shader.a.glsl"}, {"type": "user-shader.c.glsl"}]"#,
            types: [module]
        )
        #expect(editor.rows.map(\.name) == ["c.glsl", "gone", "a.glsl", "b.metal"], "Another module's type is no user shader; each type once")
        #expect(editor.rows.map(\.isChecked) == [true, true, true, false])
        #expect(editor.rows[1].file == nil, "Listed, not imported")
        #expect(editor.rows[3].file?.tags == ["LUMA", "CHROMA"])
    }

    @Test func checkingAppendsAnEntryAndUncheckingRemovesEveryOne() throws {
        let editor = try start(#"[{"type": "user-shader.a.glsl"}, {"type": "x"}, {"type": "user-shader.a.glsl"}]"#)
        editor[isChecked: "user-shader.b.metal"] = true
        #expect(playerTypes == ["user-shader.a.glsl", "x", "user-shader.a.glsl", "user-shader.b.metal"])
        #expect(playerEntries.last?.keys == ["type", "bypass", "strength", "gain", "taps"], "With its parameters' defaults")
        #expect(try String(contentsOf: fileURL, encoding: .utf8).contains(#"{"type": "user-shader.b.metal", "bypass": false"#))
        editor[isChecked: "user-shader.a.glsl"] = false
        #expect(playerTypes == ["x", "user-shader.b.metal"])
        #expect(editor.rows.map(\.name) == ["x", "b.metal", "a.glsl", "c.glsl"], "Unchecked, it joins the others by name")
    }

    @Test func uncheckingAShaderNotImportedDropsItsRow() throws {
        let editor = try start(#"[{"type": "gone"}]"#)
        editor.selection = "gone"
        editor[isChecked: "gone"] = false
        #expect(playerEntries.isEmpty)
        #expect(!editor.rows.contains { $0.type == "gone" })
        #expect(editor.selection == nil)
    }

    /// Only checked rows move, and they stay above the unchecked ones; each type's entries move together, other
    /// modules' entries stay in place.
    @Test func dragReordersOnlyCheckedRows() throws {
        let module = PlayerNodeType(id: "blur", title: "Blur", runtime: "metal4", graph: .display)
        let editor = try start(
            #"[{"type": "user-shader.a.glsl"}, {"type": "blur"}, {"type": "user-shader.b.metal"}, {"type": "user-shader.a.glsl"}]"#,
            types: [module]
        )
        editor.move(fromOffsets: [0], toOffset: 2)
        #expect(playerTypes == ["user-shader.b.metal", "blur", "user-shader.a.glsl", "user-shader.a.glsl"])
        editor.move(fromOffsets: [0], toOffset: 3)
        #expect(playerTypes == ["user-shader.a.glsl", "blur", "user-shader.a.glsl", "user-shader.b.metal"], "Dropped below an unchecked row")
        editor.move(fromOffsets: [2], toOffset: 0)
        #expect(playerTypes == ["user-shader.a.glsl", "blur", "user-shader.a.glsl", "user-shader.b.metal"], "An unchecked row does not move in")
    }

    /// Show in Finder opens the module's folder; one it cannot make says why.
    @Test func directoryIsTheModulesOrSaysWhyNot() throws {
        let editor = try start()
        #expect(editor.list?.hasDirectory == true)
        #expect(editor.directory() == shaderDirectory)
        #expect(editor.model.errorMessage == nil)
        shaderDirectory = nil
        #expect(editor.directory() == nil)
        #expect(editor.model.errorMessage != nil)
    }

    /// The Move Up and Move Down actions of VoiceOver and the context menu.
    @Test func moveUpAndDownStayAmongTheChecked() throws {
        let editor = try start(#"[{"type": "user-shader.a.glsl"}, {"type": "user-shader.b.metal"}]"#)
        #expect(!editor.canMove("user-shader.a.glsl", by: -1))
        #expect(!editor.canMove("user-shader.b.metal", by: 1))
        #expect(!editor.canMove("user-shader.c.glsl", by: -1), "Unchecked")
        editor.move("user-shader.b.metal", by: -1)
        #expect(playerTypes == ["user-shader.b.metal", "user-shader.a.glsl"])
        editor.move("user-shader.b.metal", by: -1)
        #expect(playerTypes == ["user-shader.b.metal", "user-shader.a.glsl"])
    }

    /// Dropped or opened files the list takes are imported, checked after the others, and the last one selected.
    @Test func importChecksTheImportedFiles() throws {
        let editor = try start(#"[{"type": "user-shader.a.glsl"}]"#)
        editor.importFiles([URL(filePath: "/tmp/d.glsl"), URL(filePath: "/tmp/notes.txt"), URL(filePath: "/tmp/a.glsl"), URL(filePath: "/tmp/e.METAL")])
        #expect(playerTypes == ["user-shader.a.glsl", "user-shader.d.glsl", "user-shader.e.METAL"], "Imported again, a.glsl keeps its place")
        #expect(editor.rows.map(\.name) == ["a.glsl", "d.glsl", "e.METAL", "b.metal", "c.glsl"])
        #expect(editor.selection == "user-shader.e.METAL")
        #expect(!editor.accepts(URL(filePath: "/tmp/notes.txt")))
        #expect(try !editor.accepts(#require(URL(string: "https://example.com/x.glsl"))), "A web link is not downloaded")
    }

    /// The files before the failure stay imported and checked.
    @Test func failedImportExplainsWhy() throws {
        let editor = try start()
        editor.importFiles([URL(filePath: "/tmp/d.glsl"), URL(filePath: "/tmp/bad.glsl"), URL(filePath: "/tmp/e.glsl")])
        #expect(editor.model.errorMessage != nil)
        #expect(playerTypes == ["user-shader.d.glsl"])
        #expect(editor.rows.map(\.name) == ["d.glsl", "a.glsl", "b.metal", "c.glsl"])
    }

    @Test func removeDeletesTheFileAndTakesItsEntriesOff() throws {
        let editor = try start(#"[{"type": "user-shader.a.glsl"}, {"type": "user-shader.c.glsl"}, {"type": "gone"}, {"type": "user-shader.a.glsl"}]"#)
        #expect(editor.isImported("user-shader.a.glsl") && !editor.isImported("gone"), "Only an imported one deletes a file")
        editor.selection = "user-shader.a.glsl"
        editor.removeSelection()
        #expect(editor.pendingRemoval == "user-shader.a.glsl" && editor.isConfirmingRemoval, "Asks first")
        #expect(editor.name(of: "user-shader.a.glsl") == "a.glsl" && editor.name(of: "gone") == "gone")
        editor.isConfirmingRemoval = false
        #expect(editor.pendingRemoval == nil, "Cancelled")
        #expect(files.contains { $0.name == "a.glsl" })
        editor.remove("user-shader.a.glsl")
        #expect(!files.contains { $0.name == "a.glsl" })
        #expect(playerTypes == ["user-shader.c.glsl", "gone"])
        #expect(editor.selection == nil)
        editor.remove("gone")
        #expect(playerTypes == ["user-shader.c.glsl"])
        #expect(editor.rows.map(\.name) == ["c.glsl", "b.metal"])
    }

    /// Each shader's own: the first entry of its type, which another shader's parameter of the same name leaves alone.
    @Test func parametersSetTheFirstEntry() throws {
        let editor = try start(#"[{"type": "user-shader.a.glsl"}, {"type": "user-shader.b.metal"}, {"type": "user-shader.a.glsl"}]"#)
        let a = "user-shader.a.glsl"
        #expect(editor[choice: a, parameter: "mode"] == "fast")
        #expect(editor[number: a, parameter: "strength"] == 0.5)
        editor[choice: a, parameter: "mode"] = "best"
        #expect(playerEntries[0]["mode"] == .string("best"))
        #expect(playerEntries[2]["mode"] == nil, "Only the first")
        #expect(editor.isAdjusted(a, parameter: Self.mode))
        editor.reset(a, parameter: Self.mode)
        #expect(playerEntries[0]["mode"] == .string("fast"))
        #expect(!editor.isAdjusted(a, parameter: Self.mode))
    }

    @Test func slidersRoundAndWriteOnceTheySettle() async throws {
        let editor = try start(#"[{"type": "user-shader.a.glsl"}, {"type": "user-shader.b.metal"}]"#)
        editor[number: "user-shader.a.glsl", parameter: "strength"] = 0.1234
        #expect(editor[number: "user-shader.a.glsl", parameter: "strength"] == 0.12, "About a hundred steps, shown at once")
        #expect(playerEntries[0]["strength"] == nil, "Not yet written")
        try await #require(editor.model.sliderWrite).value
        #expect(playerEntries[0]["strength"] == .double(0.12))
        #expect(playerEntries[1]["strength"] == nil, "Another shader's of the same name")
    }

    /// A number without bounds is typed in a field: written at once, with its decimals; an integer rounds.
    @Test func unboundedNumbersWriteAtOnce() throws {
        let editor = try start(#"[{"type": "user-shader.b.metal"}]"#)
        let b = "user-shader.b.metal"
        #expect(Self.gain.isUnbounded && Self.taps.isUnbounded && !Self.strength.isUnbounded)
        editor[number: b, parameter: "gain"] = 1234.5678
        #expect(playerEntries[0]["gain"] == .double(1234.5678))
        editor[number: b, parameter: "taps"] = 6.6
        #expect(playerEntries[0]["taps"] == .int(7))
        editor[number: b, parameter: "gain"] = .infinity
        #expect(playerEntries[0]["gain"] == .double(1234.5678), "Not finite: ignored")
        editor[number: b, parameter: "gain"] = -1e300
        #expect(playerEntries[0]["gain"] == .double(-Double(Float.greatestFiniteMagnitude)), "Clamped to a float")
    }

    /// Playback's statistics go to a row by its first entry, only while that entry holds the type they were taken for,
    /// e.g. not while playback's list is reordered through MCP without saving.
    @Test func statisticsFollowTheirEntries() throws {
        let editor = try start(#"[{"type": "user-shader.c.glsl"}, {"type": "user-shader.a.glsl"}]"#)
        let skipped = UserShaderStatistics(
            type: "user-shader.a.glsl", skippedHooks: [UserShaderStatistics.SkippedHook(hook: "plane(rgb)", reason: "nv12 has no rgb plane")]
        )
        let failed = UserShaderStatistics(type: "user-shader.c.glsl", skipReason: "line 3: unknown directive //!FOO")
        editor.update(statistics: [1: skipped, 0: failed])
        #expect(editor.statistics(of: "user-shader.a.glsl") == skipped)
        #expect(editor.statistics(of: "user-shader.c.glsl") == failed)

        // Playback's list, swapped through MCP: settings.json's entries hold other types.
        editor.update(statistics: [0: UserShaderStatistics(type: "user-shader.a.glsl"), 1: UserShaderStatistics(type: "user-shader.c.glsl")])
        #expect(editor.statistics(of: "user-shader.a.glsl") == nil)
        #expect(editor.statistics(of: "user-shader.c.glsl") == nil)
    }

    @Test func noListWithoutTheModule() throws {
        offersList = false
        let editor = try start()
        #expect(editor.list == nil)
    }

    @Test func searchFindsUserShaders() throws {
        let editor = try start()
        let catalog = ModuleViewTests.Catalog()
        catalog.fileLists = [list]
        let search = SettingsSearch(model: editor.model, catalog: catalog, locale: Locale(identifier: "zh-Hant"))
        let panes = SettingsPane.builtIn
        #expect(search.results(for: "render.display-nodes", in: panes)?.map(\.pane) == [.processing])
        #expect(SettingsSearch(model: editor.model, catalog: nil).results(for: "render.display-nodes", in: panes) == [])
    }

    @Test func rowProblemsAreTranslated() {
        #expect(Localization.resolve(.flowUI("Skipped at \("main"): \("x")"), "zh-Hant") == "於 main 已略過：x")
        #expect(Localization.resolve(.flowUI("Not imported"), "zh-Hant") == "未匯入")
        #expect(Localization.resolve(.flowUI("Bypassed: \("x")"), "zh-Hant") == "已旁通：x")
        #expect(Localization.resolve(.flowUI("GPU \("1.2") ms per frame"), "zh-Hant") == "GPU 每幀 1.2 ms")
    }

    /// Rows with tags, problems, and every kind of parameter, expanded, lay out.
    @Test func rowsLayOut() throws {
        let editor = try start(#"[{"type": "user-shader.a.glsl"}, {"type": "user-shader.b.metal"}, {"type": "gone"}]"#)
        editor.update(statistics: [
            0: UserShaderStatistics(
                type: "user-shader.a.glsl",
                skippedHooks: [UserShaderStatistics.SkippedHook(hook: "main", reason: "x")],
                gpuTimePerFrame: .microseconds(1200),
                bypassReason: "took 50.0 ms"
            ),
            1: UserShaderStatistics(type: "user-shader.b.metal", skipReason: "does not compile"),
        ])
        for selection in ["user-shader.a.glsl", "user-shader.b.metal", "user-shader.c.glsl"] {
            editor.selection = selection
            let host = NSHostingView(rootView: Form { UserShadersSection(editor: editor) }.formStyle(.grouped))
            host.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
            host.layoutSubtreeIfNeeded()
            #expect(host.fittingSize.height > 0)
        }
    }
}
