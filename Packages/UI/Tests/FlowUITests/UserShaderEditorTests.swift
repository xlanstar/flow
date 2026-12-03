@testable import FlowUI
import AppKit
import FlowController
import FlowModuleUI
import FlowPlayerAPI
import FlowSettings
import Foundation
import SwiftUI
import Testing

/// The Processing page's User Shaders section edits `render.user-shaders` and `render.user-shader-opts` in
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
    let controller = PlayerController(vocabulary: FrontendVocabulary(properties: [
        PropertyDescriptor(.renderUserShaders, default: [], savable: true, summary: "Shaders."),
        PropertyDescriptor(.renderUserShaderOpts, default: PropertyObject(), savable: true, summary: "Parameters."),
    ]))
    lazy var settings = SettingsFile(directory: directory, sink: controller)
    var fileURL: URL { directory.appending(path: "settings.json") }
    /// The module's files, by name.
    var files: [ModuleFileList.File] = [
        ModuleFileList.File(name: "a.glsl", tags: ["MAIN"], parameters: [strength, mode]),
        ModuleFileList.File(name: "b.metal", tags: ["LUMA", "CHROMA"], parameters: [strength, gain, taps]),
        ModuleFileList.File(name: "c.glsl", tags: ["OUTPUT"]),
    ]
    var problems: [String: String] = [:]
    var offersList = true
    /// What the list's `directory` returns; `nil` throws.
    var shaderDirectory: URL? = URL(filePath: "/tmp/shaders", directoryHint: .isDirectory)

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    /// A list that imports a URL by its file name, failing for `bad.glsl`.
    var list: ModuleFileList {
        ModuleFileList(
            property: "render.user-shaders",
            fileExtensions: ["glsl", "metal"],
            files: { [unowned self] in files.sorted { $0.name < $1.name } },
            importFile: { [unowned self] url in
                let name = url.lastPathComponent
                guard name != "bad.glsl" else { throw CocoaError(.fileReadCorruptFile) }
                files.removeAll { $0.name == name }
                files.append(ModuleFileList.File(name: name, tags: ["MAIN"]))
                return name
            },
            remove: { [unowned self] name in files.removeAll { $0.name == name } },
            problems: { [unowned self] in problems },
            directory: { [unowned self] in
                guard let shaderDirectory else { throw CocoaError(.fileNoSuchFile) }
                return shaderDirectory
            }
        )
    }

    /// An editor of `settings` in settings.json.
    func start(_ settings: String = "{}") throws -> UserShaderEditor {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try settings.write(to: fileURL, atomically: true, encoding: .utf8)
        self.settings.start()
        let editor = UserShaderEditor(model: SettingsModel(settings: self.settings, player: controller)) { [unowned self] in
            offersList ? list : nil
        }
        editor.reload()
        return editor
    }

    var playerShaders: [String] {
        controller.value(of: .renderUserShaders)
    }

    var playerOptions: PropertyObject {
        controller.value(of: .renderUserShaderOpts)
    }

    @Test func rowsListCheckedInOrderThenTheOthersByName() throws {
        let editor = try start(#"{"render.user-shaders": ["c.glsl", "gone.glsl", "a.glsl"]}"#)
        #expect(editor.rows.map(\.name) == ["c.glsl", "gone.glsl", "a.glsl", "b.metal"])
        #expect(editor.rows.map(\.isChecked) == [true, true, true, false])
        #expect(editor.rows[1].file == nil, "Listed, not imported")
        #expect(editor.rows[3].file?.tags == ["LUMA", "CHROMA"])
    }

    @Test func checkingAppendsAndUncheckingRemoves() throws {
        let editor = try start(#"{"render.user-shaders": ["a.glsl"]}"#)
        editor[isChecked: "c.glsl"] = true
        #expect(playerShaders == ["a.glsl", "c.glsl"])
        #expect(try String(contentsOf: fileURL, encoding: .utf8).contains(#""render.user-shaders": ["a.glsl", "c.glsl"]"#))
        editor[isChecked: "a.glsl"] = false
        #expect(playerShaders == ["c.glsl"])
        #expect(editor.rows.map(\.name) == ["c.glsl", "a.glsl", "b.metal"], "Unchecked, it joins the others by name")
    }

    @Test func uncheckingAShaderNotImportedDropsItsRow() throws {
        let editor = try start(#"{"render.user-shaders": ["gone.glsl"]}"#)
        editor.selection = "gone.glsl"
        editor[isChecked: "gone.glsl"] = false
        #expect(playerShaders.isEmpty)
        #expect(!editor.rows.contains { $0.name == "gone.glsl" })
        #expect(editor.selection == nil)
    }

    /// Only checked rows move, and they stay above the unchecked ones.
    @Test func dragReordersOnlyCheckedRows() throws {
        let editor = try start(#"{"render.user-shaders": ["a.glsl", "b.metal"]}"#)
        editor.move(fromOffsets: [0], toOffset: 2)
        #expect(playerShaders == ["b.metal", "a.glsl"])
        editor.move(fromOffsets: [0], toOffset: 3)
        #expect(playerShaders == ["a.glsl", "b.metal"], "Dropped below an unchecked row, it is last of the checked")
        editor.move(fromOffsets: [2], toOffset: 0)
        #expect(playerShaders == ["a.glsl", "b.metal"], "An unchecked row does not move into the list")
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
        let editor = try start(#"{"render.user-shaders": ["a.glsl", "b.metal"]}"#)
        #expect(!editor.canMove("a.glsl", by: -1))
        #expect(!editor.canMove("b.metal", by: 1))
        #expect(!editor.canMove("c.glsl", by: -1), "Unchecked")
        editor.move("b.metal", by: -1)
        #expect(playerShaders == ["b.metal", "a.glsl"])
        editor.move("b.metal", by: -1)
        #expect(playerShaders == ["b.metal", "a.glsl"])
    }

    /// Dropped or opened files the list takes are imported, checked after the others, and the last one selected.
    @Test func importChecksTheImportedFiles() throws {
        let editor = try start(#"{"render.user-shaders": ["a.glsl"]}"#)
        editor.importFiles([URL(filePath: "/tmp/d.glsl"), URL(filePath: "/tmp/notes.txt"), URL(filePath: "/tmp/a.glsl"), URL(filePath: "/tmp/e.METAL")])
        #expect(playerShaders == ["a.glsl", "d.glsl", "e.METAL"], "Re-imported, a.glsl keeps its place")
        #expect(editor.rows.map(\.name) == ["a.glsl", "d.glsl", "e.METAL", "b.metal", "c.glsl"])
        #expect(editor.selection == "e.METAL")
        #expect(!editor.accepts(URL(filePath: "/tmp/notes.txt")))
        #expect(try !editor.accepts(#require(URL(string: "https://example.com/x.glsl"))), "A web link is not downloaded")
    }

    /// The files before the failure stay imported and checked.
    @Test func failedImportExplainsWhy() throws {
        let editor = try start()
        editor.importFiles([URL(filePath: "/tmp/d.glsl"), URL(filePath: "/tmp/bad.glsl"), URL(filePath: "/tmp/e.glsl")])
        #expect(editor.model.errorMessage != nil)
        #expect(playerShaders == ["d.glsl"])
        #expect(editor.rows.map(\.name) == ["d.glsl", "a.glsl", "b.metal", "c.glsl"])
    }

    @Test func removeDeletesTheFileAndTakesItOffTheList() throws {
        let editor = try start(#"{"render.user-shaders": ["a.glsl", "c.glsl", "gone.glsl"]}"#)
        #expect(editor.isImported("a.glsl") && !editor.isImported("gone.glsl"), "Only an imported one deletes a file")
        editor.selection = "a.glsl"
        editor.removeSelection()
        #expect(editor.pendingRemoval == "a.glsl" && editor.isConfirmingRemoval, "Asks first")
        editor.isConfirmingRemoval = false
        #expect(editor.pendingRemoval == nil, "Cancelled")
        #expect(files.contains { $0.name == "a.glsl" })
        editor.remove("a.glsl")
        #expect(!files.contains { $0.name == "a.glsl" })
        #expect(playerShaders == ["c.glsl", "gone.glsl"])
        #expect(editor.selection == nil)
        editor.remove("gone.glsl")
        #expect(playerShaders == ["c.glsl"])
        #expect(editor.rows.map(\.name) == ["c.glsl", "b.metal"])
    }

    @Test func parametersSetTheSharedOptions() throws {
        let editor = try start(#"{"render.user-shaders": ["a.glsl"]}"#)
        #expect(editor[choice: "a.glsl", parameter: "mode"] == "fast")
        #expect(editor[number: "a.glsl", parameter: "strength"] == 0.5)
        editor[choice: "a.glsl", parameter: "mode"] = "best"
        #expect(playerOptions == ["mode": .string("best")])
        #expect(editor.isAdjusted("a.glsl", parameter: Self.mode))
        #expect(editor.otherShaders(sharing: "strength", with: "a.glsl") == ["b.metal"])
        #expect(editor.otherShaders(sharing: "mode", with: "a.glsl").isEmpty)
        editor.reset(Self.mode)
        #expect(playerOptions == [:], "Back to each shader's own default")
        #expect(!editor.isAdjusted("a.glsl", parameter: Self.mode))
    }

    /// mpv also takes an `ENUM` by index.
    @Test func choicesReadAnIndex() throws {
        let editor = try start(#"{"render.user-shader-opts": {"mode": 1}}"#)
        #expect(editor[choice: "a.glsl", parameter: "mode"] == "best")
    }

    @Test func slidersRoundAndWriteOnceTheySettle() async throws {
        let editor = try start()
        editor[number: "a.glsl", parameter: "strength"] = 0.1234
        #expect(editor[number: "a.glsl", parameter: "strength"] == 0.12, "About a hundred steps, shown at once")
        #expect(playerOptions == [:], "Not yet written")
        try await #require(editor.model.sliderWrite).value
        #expect(playerOptions == ["strength": .double(0.12)])
    }

    /// A number without bounds is typed in a field: written at once, with its decimals; an integer rounds.
    @Test func unboundedNumbersWriteAtOnce() throws {
        let editor = try start()
        #expect(Self.gain.isUnbounded && Self.taps.isUnbounded && !Self.strength.isUnbounded)
        editor[number: "b.metal", parameter: "gain"] = 1234.5678
        #expect(playerOptions == ["gain": .double(1234.5678)])
        editor[number: "b.metal", parameter: "taps"] = 6.6
        #expect(playerOptions == ["gain": .double(1234.5678), "taps": .int(7)])
        editor[number: "b.metal", parameter: "gain"] = .infinity
        #expect(playerOptions["gain"] == .double(1234.5678), "Not finite: ignored")
        editor[number: "b.metal", parameter: "gain"] = -1e300
        #expect(playerOptions["gain"] == .double(-Double(Float.greatestFiniteMagnitude)), "Clamped to a float")
    }

    /// The module's build failures and playback's statistics go to the rows by name, whatever the list's order is by
    /// then, e.g. set through MCP without saving.
    @Test func problemsFollowTheirShaders() throws {
        let editor = try start(#"{"render.user-shaders": ["c.glsl", "a.glsl"]}"#)
        problems = ["c.glsl": "line 3: unknown directive //!FOO"]
        let skipped = UserShaderStatistics(skippedHooks: [UserShaderStatistics.SkippedHook(hook: "plane(rgb)", reason: "nv12 has no rgb plane")])
        editor.update(statistics: ["a.glsl": skipped])
        #expect(editor.buildProblems == problems)
        #expect(editor.statistics == ["a.glsl": skipped])

        try controller.set(.renderUserShaders, to: ["a.glsl", "c.glsl"])
        editor.update(statistics: ["a.glsl": skipped])
        #expect(editor.statistics == ["a.glsl": skipped])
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
        let panes = SettingsPane.groups.flatMap(\.self)
        #expect(search.results(for: "render.user-shader-opts", in: panes)?.map(\.pane) == [.processing])
        #expect(SettingsSearch(model: editor.model, catalog: nil).results(for: "render.user-shaders", in: panes) == [])
    }

    @Test func rowProblemsAreTranslated() {
        #expect(Localization.resolve(.flowUI("Skipped at \("main"): \("x")"), "zh-Hant") == "於 main 已略過：x")
        #expect(Localization.resolve(.flowUI("Not imported"), "zh-Hant") == "未匯入")
        #expect(Localization.resolve(.flowUI("Bypassed: \("x")"), "zh-Hant") == "已旁通：x")
        #expect(Localization.resolve(.flowUI("GPU \("1.2") ms per frame"), "zh-Hant") == "GPU 每幀 1.2 ms")
    }

    /// Rows with tags, problems, and every kind of parameter, expanded, lay out.
    @Test func rowsLayOut() throws {
        let editor = try start(#"{"render.user-shaders": ["a.glsl", "b.metal", "gone.glsl"]}"#)
        problems = ["gone.glsl": "gone.glsl is not imported"]
        editor.update(statistics: [
            "a.glsl": UserShaderStatistics(
                skippedHooks: [UserShaderStatistics.SkippedHook(hook: "main", reason: "x")],
                gpuTimePerFrame: .microseconds(1200),
                bypassReason: "took 50.0 ms"
            ),
            "b.metal": UserShaderStatistics(gpuTimePerFrame: .microseconds(300)),
        ])
        for selection in ["a.glsl", "b.metal", "c.glsl"] {
            editor.selection = selection
            let host = NSHostingView(rootView: Form { UserShadersSection(editor: editor) }.formStyle(.grouped))
            host.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
            host.layoutSubtreeIfNeeded()
            #expect(host.fittingSize.height > 0)
        }
    }
}
