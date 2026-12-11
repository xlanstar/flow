@testable import FlowUI
import AppKit
import FlowController
import FlowModuleUI
import FlowPlayerAPI
import FlowSettings
import Foundation
import SwiftUI
import Testing

/// The Processing page edits `render.frame-nodes` in settings.json, offering the types of `render.node-types`.
@MainActor
final class FrameNodeEditorTests {
    static let strength = NodeParameter(name: "strength", title: "Strength", kind: .number(0...1, isInteger: false), defaultValue: .double(0.5))
    static let radius = NodeParameter(name: "radius", title: "Radius", kind: .number(1...8, isInteger: true), defaultValue: .int(2))
    static let sharp = NodeParameter(name: "sharp", title: "Sharp", kind: .bool, defaultValue: .bool(false))
    static let mode = NodeParameter(name: "mode", title: "Mode", kind: .choice(["fast", "best"]), defaultValue: .string("fast"))
    static let script = NodeParameter(name: "script", title: "Script", kind: .file(extensions: ["vpy"]), defaultValue: .string(""))
    static let blur = PlayerNodeType(id: "blur", title: "Blur", runtime: "mock-frame", parameters: [strength, radius, sharp, mode])
    static let denoise = PlayerNodeType(id: "denoise", title: "Denoise", runtime: "other")
    static let vs = PlayerNodeType(id: "vs", title: "Script", runtime: "mock-frame", parameters: [script], files: ["script": ["a.vpy"]])

    let directory = URL.temporaryDirectory.appending(path: "FlowFrameNodeEditorTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    let controller = PlayerController(vocabulary: .flowUI)
    lazy var settings = SettingsFile(directory: directory, sink: controller)
    var fileURL: URL { directory.appending(path: "settings.json") }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    /// An editor of `nodes` in settings.json, offering `types`.
    func start(_ nodes: String = "[]", types: [PlayerNodeType] = [blur, denoise, vs]) throws -> FrameNodeEditor {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try #"{"render.frame-nodes": \#(nodes)}"#.write(to: fileURL, atomically: true, encoding: .utf8)
        controller.publish(.renderNodeTypes, types)
        settings.start()
        return FrameNodeEditor(model: SettingsModel(settings: settings, player: controller))
    }

    /// The types of the entries in the player, in order.
    var playerTypes: [String] {
        controller.value(of: .renderFrameNodes).compactMap { String(propertyValue: $0["type"] ?? .null) }
    }

    @Test func typesGroupByRuntimeInOrder() throws {
        let editor = try start()
        #expect(editor.typesByRuntime.map(\.runtime) == ["mock-frame", "other"])
        #expect(editor.typesByRuntime.map { $0.types.map(\.id) } == [["blur", "vs"], ["denoise"]])
    }

    /// A type a module writes itself, as SVP's, is not offered, while its entries still show.
    @Test func typesLeaveOutUnaddable() throws {
        let svp = PlayerNodeType(id: "svp", title: "SVP", runtime: "other", isAddable: false)
        let editor = try start(#"[{"type": "svp"}]"#, types: [Self.blur, svp])
        #expect(editor.typesByRuntime.map { $0.types.map(\.id) } == [["blur"]])
        #expect(editor.type(at: 0) == svp)
    }

    /// A Display type's entry would be left out of this list, e.g. an imported shader's.
    @Test func typesLeaveOutDisplayTypes() throws {
        let shader = PlayerNodeType(id: "user-shader.a.glsl", title: "a.glsl", runtime: "mock-frame", graph: .display)
        let editor = try start(types: [Self.blur, shader])
        #expect(editor.frameTypes == [Self.blur])
        #expect(editor.typesByRuntime.map { $0.types.map(\.id) } == [["blur"]])
        let search = SettingsSearch(model: editor.model, catalog: nil, locale: Locale(identifier: "en"))
        #expect(search.results(for: "a.glsl", in: [.processing]) == [])
        #expect(search.results(for: "Blur", in: [.processing])?.first?.matches == ["Blur"])
    }

    @Test func addAppendsDefaultsAndSelects() throws {
        let editor = try start()
        editor.add(Self.denoise)
        editor.add(Self.blur)
        #expect(controller.value(of: .renderFrameNodes) == [
            ["type": .string("denoise"), "bypass": .bool(false)],
            ["type": .string("blur"), "bypass": .bool(false), "strength": .double(0.5), "radius": .int(2), "sharp": .bool(false), "mode": .string("fast")],
        ])
        #expect(editor.selection == 1, "Shows the new entry's parameters")
        #expect(try String(contentsOf: fileURL, encoding: .utf8).contains(#"{"type": "denoise", "bypass": false}"#))
    }

    @Test func removeKeepsTheSelectionOnItsRow() throws {
        let editor = try start(#"[{"type": "blur"}, {"type": "denoise"}, {"type": "vs"}]"#)
        editor.selection = 2
        editor.remove(at: 0)
        #expect(playerTypes == ["denoise", "vs"])
        #expect(editor.selection == 1)
        editor.removeSelection()
        #expect(playerTypes == ["denoise"])
        #expect(editor.selection == nil)
        editor.removeSelection()
        #expect(playerTypes == ["denoise"], "Nothing selected")
    }

    @Test func dragMovesRowsAndTheSelection() throws {
        let editor = try start(#"[{"type": "blur"}, {"type": "denoise"}, {"type": "vs"}]"#)
        editor.selection = 0
        editor.move(fromOffsets: [0], toOffset: 3)
        #expect(playerTypes == ["denoise", "vs", "blur"])
        #expect(editor.selection == 2)
    }

    /// The Move Up and Move Down actions of VoiceOver and the context menu.
    @Test func moveUpAndDownStayInTheList() throws {
        let editor = try start(#"[{"type": "blur"}, {"type": "denoise"}, {"type": "vs"}]"#)
        #expect(!editor.canMove(at: 0, by: -1))
        #expect(!editor.canMove(at: 2, by: 1))
        #expect(editor.canMove(at: 1, by: -1) && editor.canMove(at: 1, by: 1))
        editor.selection = 1
        editor.move(at: 1, by: 1)
        #expect(playerTypes == ["blur", "vs", "denoise"])
        #expect(editor.selection == 2)
        editor.move(at: 1, by: -1)
        #expect(playerTypes == ["vs", "blur", "denoise"])
        editor.move(at: 0, by: -1)
        #expect(playerTypes == ["vs", "blur", "denoise"])
    }

    @Test func bypassAndParametersWriteAtOnce() throws {
        let editor = try start(#"[{"type": "blur"}]"#)
        editor[isBypassed: 0] = true
        editor[flag: 0, parameter: "sharp"] = true
        editor[string: 0, parameter: "mode"] = "best"
        #expect(controller.value(of: .renderFrameNodes) == [
            ["type": .string("blur"), "bypass": .bool(true), "strength": .double(0.5), "radius": .int(2), "sharp": .bool(true), "mode": .string("best")],
        ])
        #expect(editor.isAdjusted(0, parameter: "mode"))
        editor.reset(0, parameter: "mode")
        #expect(editor[string: 0, parameter: "mode"] == "fast")
        #expect(!editor.isAdjusted(0, parameter: "mode"))
    }

    @Test func numbersRoundAndWriteOnceTheSliderSettles() async throws {
        let editor = try start(#"[{"type": "blur"}]"#)
        editor[number: 0, parameter: "radius"] = 5.6
        editor[number: 0, parameter: "strength"] = 0.1234
        #expect(editor[number: 0, parameter: "radius"] == 6, "Whole steps, shown at once")
        #expect(editor[number: 0, parameter: "strength"] == 0.12, "About a hundred steps over the range")
        #expect(editor.isAdjusted(0, parameter: "strength"))
        #expect(controller.value(of: .renderFrameNodes).first?["strength"] == .double(0.5), "Not yet written")
        try await #require(editor.model.sliderWrite).value
        #expect(controller.value(of: .renderFrameNodes).first?["strength"] == .double(0.12))
        #expect(controller.value(of: .renderFrameNodes).first?["radius"] == .int(6))
    }

    /// Another edit includes the slider's value and writes it now; the slider's pending write does not undo the edit.
    @Test func editsWhileASliderMovesKeepBoth() async throws {
        let editor = try start(#"[{"type": "blur"}]"#)
        editor[number: 0, parameter: "radius"] = 4
        editor[isBypassed: 0] = true
        try await #require(editor.model.sliderWrite).value
        #expect(controller.value(of: .renderFrameNodes).first?["radius"] == .int(4))
        #expect(controller.value(of: .renderFrameNodes).first?["bypass"] == .bool(true))
    }

    @Test func entriesOfTypesNoModuleOffersStay() throws {
        let editor = try start(#"[{"type": "gone", "level": 3}, {"type": "blur"}]"#)
        #expect(editor.type(at: 0) == nil)
        #expect(editor.typeID(at: 0) == "gone")
        editor[isBypassed: 0] = true
        #expect(controller.value(of: .renderFrameNodes).first == ["type": .string("gone"), "level": .int(3), "bypass": .bool(true)])
    }

    @Test func choicesAndFilesKeepAValueNotOffered() throws {
        let editor = try start(#"[{"type": "blur", "mode": "fast"}, {"type": "vs", "script": "old.vpy"}]"#)
        #expect(editor.options(0, parameter: Self.mode) == ["fast", "best"])
        #expect(editor.options(1, parameter: Self.script) == ["", "a.vpy", "old.vpy"], "None, the files imported, then the removed one")
    }

    /// An import picks the file, which the importer listed in `render.node-types` before returning.
    @Test func importPicksTheImportedFile() throws {
        let editor = try start(#"[{"type": "vs"}]"#)
        let importer = NodeFileImporter(nodeType: "vs", parameter: "script") { [controller] url in
            var type = Self.vs
            type.files["script"] = ["a.vpy", url.lastPathComponent]
            controller.publish(.renderNodeTypes, [Self.blur, Self.denoise, type])
            return url.lastPathComponent
        }
        editor.importFile(URL(filePath: "/tmp/b.vpy"), with: importer, at: 0)
        #expect(controller.value(of: .renderFrameNodes).first?["script"] == .string("b.vpy"))
        #expect(editor.options(0, parameter: Self.script) == ["", "a.vpy", "b.vpy"])
    }

    @Test func failedImportExplainsWhy() throws {
        let editor = try start(#"[{"type": "vs"}]"#)
        let importer = NodeFileImporter(nodeType: "vs", parameter: "script") { _ in throw CocoaError(.fileReadNoSuchFile) }
        editor.importFile(URL(filePath: "/tmp/missing.vpy"), with: importer, at: 0)
        #expect(editor.model.errorMessage != nil)
        #expect(controller.value(of: .renderFrameNodes).first?["script"] == .string(""))
    }

    @Test func searchFindsThePageByNodeTypes() throws {
        let editor = try start()
        let search = SettingsSearch(model: editor.model, catalog: nil, locale: Locale(identifier: "zh-Hant"))
        let panes = SettingsPane.builtIn
        #expect(search.results(for: "預先處理", in: panes) == [SettingsSearch.Result(pane: .processing, matches: ["預先處理"])])
        #expect(search.results(for: "render.frame-nodes", in: panes)?.map(\.pane) == [.processing])
        #expect(search.results(for: "denoise", in: panes) == [SettingsSearch.Result(pane: .processing, matches: ["Denoise"])])
    }

    @Test(arguments: [
        (NodeParameter.Kind.number(0...1, isInteger: false), 2),
        (.number(0...0.05, isInteger: false), 4),
        (.number(-100...100, isInteger: false), 0),
        (.number(1...1, isInteger: false), 0),
        (.number(-Double.greatestFiniteMagnitude...Double.greatestFiniteMagnitude, isInteger: false), 0),
        (.number(0...10, isInteger: true), 0),
    ])
    func numbersShowAboutAHundredSteps(kind: NodeParameter.Kind, fractionLength: Int) {
        let parameter = NodeParameter(name: "n", title: "N", kind: kind, defaultValue: .double(0))
        #expect(parameter.fractionLength == fractionLength)
    }

    /// A number without bounds is typed in a field: written at once, with its decimals.
    @Test func unboundedNumbersWriteAtOnce() throws {
        let gain = NodeParameter(
            name: "gain", title: "Gain", kind: .number(-Double(Float.greatestFiniteMagnitude)...Double(Float.greatestFiniteMagnitude), isInteger: false),
            defaultValue: .double(1)
        )
        let type = PlayerNodeType(id: "gain", title: "Gain", runtime: "mock-frame", parameters: [gain])
        let editor = try start(#"[{"type": "gain"}]"#, types: [type])
        editor[number: 0, parameter: "gain"] = 1234.5678
        #expect(controller.value(of: .renderFrameNodes).first?["gain"] == .double(1234.5678))
        editor.selection = 0
        let host = NSHostingView(rootView: Form { FrameNodesSection(editor: editor, catalog: nil) }.formStyle(.grouped))
        host.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.height > 0)
    }

    /// A row moved while the open panel showed keeps its value; the file is still imported.
    @Test func importPicksNothingOnAnotherType() throws {
        let editor = try start(#"[{"type": "blur"}]"#)
        var imported: [String] = []
        let importer = NodeFileImporter(nodeType: "vs", parameter: "script") { url in
            imported.append(url.lastPathComponent)
            return url.lastPathComponent
        }
        editor.importFile(URL(filePath: "/tmp/b.vpy"), with: importer, at: 0)
        #expect(imported == ["b.vpy"])
        #expect(controller.value(of: .renderFrameNodes).first?["script"] == nil)
    }

    /// Processing shows in the sidebar only while modules offer node types or user shaders; module pages join Extensions.
    @Test func sidebarShowsProcessingOnlyWithNodeTypes() {
        let module = SettingsPane.module("m/tab")
        let offered = SettingsPane.sidebarGroups(offeringProcessing: true, modulePanes: [module])
        let none = SettingsPane.sidebarGroups(offeringProcessing: false, modulePanes: [module])
        #expect(offered.map(\.group) == [.player, .media, .control, .extensions])
        #expect(offered[1].panes == [.video, .processing, .audio, .subtitles])
        #expect(none[1].panes == [.video, .audio, .subtitles])
        #expect(none.last?.panes == [.modules, module])
    }

    /// What playback measured stays with its row when rows are removed or dragged, until the next read.
    @Test func statisticsFollowTheirRows() throws {
        let editor = try start(#"[{"type": "blur"}, {"type": "denoise"}, {"type": "vs"}]"#)
        let measured = (0..<3).map { FrameNodeStatistics(skipReason: "\($0)") }
        editor.statistics = measured
        editor.move(fromOffsets: [0], toOffset: 3)
        #expect(editor.statistics == [measured[1], measured[2], measured[0]])
        editor.remove(at: 0)
        #expect(editor.statistics == [measured[2], measured[0]])
        editor.statistics = [measured[0]]
        editor.move(fromOffsets: [1], toOffset: 0)
        #expect(editor.statistics == [FrameNodeStatistics(), measured[0]], "Rows without statistics yet")
    }

    /// Every kind of parameter, expanded, and a row of a type no module offers lay out.
    @Test func rowsLayOut() throws {
        let editor = try start(#"[{"type": "blur"}, {"type": "vs"}, {"type": "gone"}]"#)
        editor.statistics = [
            FrameNodeStatistics(timePerFrame: .milliseconds(3), retimedFrameRate: 59.94, skipReason: "error"),
            FrameNodeStatistics(bypassReason: "no frame within 1"),
        ]
        for selection in [0, 1] {
            editor.selection = selection
            let host = NSHostingView(rootView: Form { FrameNodesSection(editor: editor, catalog: nil) }.formStyle(.grouped))
            host.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
            host.layoutSubtreeIfNeeded()
            #expect(host.fittingSize.height > 0)
        }
    }
}
