@testable import FlowUI
import AppKit
import FlowController
import FlowModuleUI
import FlowPlayerAPI
import FlowSettings
import FlowSettingsAPI
import Foundation
import SwiftUI
import Testing

/// The Processing page edits `render.frame-nodes` and `render.display-nodes` in settings.json, offering the types of
/// `render.node-types`.
@MainActor
final class NodeListEditorTests {
    static let strength = NodeParameter(name: "strength", title: "Strength", kind: .number(0...1, isInteger: false), defaultValue: .double(0.5))
    static let radius = NodeParameter(name: "radius", title: "Radius", kind: .number(1...8, isInteger: true), defaultValue: .int(2))
    static let sharp = NodeParameter(name: "sharp", title: "Sharp", kind: .bool, defaultValue: .bool(false))
    static let mode = NodeParameter(name: "mode", title: "Mode", kind: .choice(["fast", "best"]), defaultValue: .string("fast"))
    static let script = NodeParameter(name: "script", title: "Script", kind: .file(extensions: ["vpy"]), defaultValue: .string(""))
    static let blur = PlayerNodeType(id: "blur", title: "Blur", runtime: "mock-frame", module: "dev.blur", parameters: [strength, radius, sharp, mode])
    static let denoise = PlayerNodeType(id: "denoise", title: "Denoise", runtime: "other", module: "dev.quiet")
    static let vs = PlayerNodeType(
        id: "vs", title: "Script", runtime: "mock-frame", module: "dev.blur", parameters: [script], files: ["script": ["a.vpy"]]
    )
    /// As a third-party module's: its id starts with the module's.
    static let upscale = PlayerNodeType(id: "dev.up.scale", title: "Upscale", runtime: "metal4", module: "dev.up", graph: .display, parameters: [mode])
    static let modules = [
        PlayerModule(id: "dev.blur", name: "Blur Pack", isDisabled: false, isActive: true),
        PlayerModule(id: "dev.quiet", name: "Quiet", isDisabled: false, isActive: true),
        PlayerModule(id: "dev.up", name: "Up", version: "1.0.0", isDisabled: false, isActive: true),
    ]

    let directory = URL.temporaryDirectory.appending(path: "FlowNodeListEditorTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    let controller = PlayerController(vocabulary: .flowUI)
    lazy var settings = SettingsFile(directory: directory, sink: controller)
    var fileURL: URL { directory.appending(path: "settings.json") }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    /// An editor of `nodes`, the list of `graph` in settings.json, offering `types`.
    func start(_ nodes: String = "[]", types: [PlayerNodeType] = [blur, denoise, vs], graph: NodeGraph = .frame) throws -> NodeListEditor {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try #"{"\#(NodeListEditor.name(of: graph))": \#(nodes)}"#.write(to: fileURL, atomically: true, encoding: .utf8)
        controller.publish(.renderNodeTypes, types)
        try controller.makeRegistrar(owner: "modules").register(PropertyDescriptor(.modulesList, default: [], readOnly: true, summary: ""))
        controller.publish(.modulesList, Self.modules)
        settings.start()
        return NodeListEditor(model: SettingsModel(settings: settings, player: controller), graph: graph)
    }

    /// The types of the entries in the player, in order.
    var playerTypes: [String] {
        controller.value(of: .renderFrameNodes).compactMap { String(propertyValue: $0["type"] ?? .null) }
    }

    @Test func typesGroupByModuleInOrder() throws {
        let editor = try start(types: [Self.blur, Self.denoise, Self.upscale, Self.vs])
        #expect(editor.addableTypes.map(\.source) == ["Blur Pack", "Quiet"], "Titled by the modules' names; the other graph's left out")
        #expect(editor.addableTypes.map { $0.types.map(\.id) } == [["blur", "vs"], ["denoise"]])
    }

    /// A type a module writes itself, as SVP's, is not offered, while its entries still show.
    @Test func typesLeaveOutUnaddable() throws {
        let svp = PlayerNodeType(id: "svp", title: "SVP", runtime: "other", isAddable: false)
        let editor = try start(#"[{"type": "svp"}]"#, types: [Self.blur, svp])
        #expect(editor.addableTypes.map { $0.types.map(\.id) } == [["blur"]])
        #expect(editor.type(at: 0) == svp)
    }

    /// Display types go in the other list, any number of times each with its own parameters.
    @Test func displayListTakesDisplayTypes() throws {
        let editor = try start(#"[{"type": "dev.up.scale", "bypass": false, "mode": "best"}]"#, types: [Self.blur, Self.upscale], graph: .display)
        #expect(editor.addableTypes.map { $0.types.map(\.id) } == [["dev.up.scale"]])
        editor.add(Self.upscale)
        editor[string: 1, parameter: "mode"] = "best"
        editor[string: 0, parameter: "mode"] = "fast"
        #expect(controller.value(of: .renderDisplayNodes) == [
            ["type": .string("dev.up.scale"), "bypass": .bool(false), "mode": .string("fast")],
            ["type": .string("dev.up.scale"), "bypass": .bool(false), "mode": .string("best")],
        ])
        #expect(controller.value(of: .renderFrameNodes).isEmpty)
    }

    /// The list shows while a module offers types for it, or entries wait for one that does.
    @Test func offeredWithTypesOrEntries() throws {
        let editor = try start(#"[{"type": "gone"}]"#, types: [])
        #expect(editor.isOffered)
        #expect(ProcessingSettingsPane.isOffered(model: editor.model, catalog: nil))
        editor.remove(at: 0)
        #expect(!editor.isOffered)
        #expect(!ProcessingSettingsPane.isOffered(model: editor.model, catalog: nil))
        controller.publish(.renderNodeTypes, [Self.upscale])
        #expect(!editor.isOffered, "The other list's")
        #expect(NodeListEditor(model: editor.model, graph: .display).isOffered)
        #expect(ProcessingSettingsPane.isOffered(model: editor.model, catalog: nil))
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

    /// Off, an entry keeps its place and parameters.
    @Test func turningOffAndParametersWriteAtOnce() throws {
        let editor = try start(#"[{"type": "blur"}]"#)
        #expect(editor[isOn: 0])
        editor[isOn: 0] = false
        editor[flag: 0, parameter: "sharp"] = true
        editor[string: 0, parameter: "mode"] = "best"
        #expect(try text == #"{"render.frame-nodes": [{"type": "blur", "bypass": true, "sharp": true, "mode": "best"}]}"#, "Only those")
        #expect(controller.value(of: .renderFrameNodes).first?["radius"] == .int(2))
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
        editor[isOn: 0] = false
        try await #require(editor.model.sliderWrite).value
        #expect(controller.value(of: .renderFrameNodes).first?["radius"] == .int(4))
        #expect(controller.value(of: .renderFrameNodes).first?["bypass"] == .bool(true))
    }

    @Test func entriesOfTypesNoModuleOffersStay() throws {
        let editor = try start(#"[{"type": "gone", "level": 3}, {"type": "blur"}]"#)
        #expect(editor.type(at: 0) == nil)
        #expect(editor.typeID(at: 0) == "gone")
        editor[isOn: 0] = false
        #expect(controller.value(of: .renderFrameNodes).first == ["type": .string("gone"), "level": .int(3), "bypass": .bool(true)])
    }

    /// A file no longer imported shows, as playback says it is missing; a choice not offered plays as the default.
    @Test func pickersShowWhatPlays() throws {
        let editor = try start(#"[{"type": "blur", "mode": "gone"}, {"type": "vs", "script": "old.vpy"}]"#)
        #expect(editor[string: 0, parameter: "mode"] == "fast")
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
        let editor = try start(types: [Self.blur, Self.denoise, Self.upscale])
        let search = SettingsSearch(model: editor.model, catalog: nil, locale: Locale(identifier: "zh-Hant"))
        let panes = SettingsPane.builtIn
        #expect(search.results(for: "預先處理", in: panes) == [SettingsSearch.Result(pane: .processing, matches: ["預先處理"])])
        #expect(search.results(for: "render.frame-nodes", in: panes)?.map(\.pane) == [.processing])
        #expect(search.results(for: "後處理", in: panes) == [SettingsSearch.Result(pane: .processing, matches: ["後處理"])])
        #expect(search.results(for: "render.display-nodes", in: panes)?.map(\.pane) == [.processing])
        #expect(search.results(for: "denoise", in: panes) == [SettingsSearch.Result(pane: .processing, matches: ["Denoise"])])
        #expect(search.results(for: "upsc", in: panes) == [SettingsSearch.Result(pane: .processing, matches: ["Upscale"])])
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
        let host = NSHostingView(rootView: Form { NodeListSection(editor: editor, catalog: nil) }.formStyle(.grouped))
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

    /// Processing shows in the sidebar only while it has something to show; module pages join Extensions.
    @Test func sidebarShowsProcessingOnlyWithNodeTypes() {
        let module = SettingsPane.module("m/tab")
        let offered = SettingsPane.sidebarGroups(offeringProcessing: true, modulePanes: [module])
        let none = SettingsPane.sidebarGroups(offeringProcessing: false, modulePanes: [module])
        #expect(offered.map(\.group) == [.player, .media, .control, .extensions])
        #expect(offered[1].panes == [.video, .processing, .audio, .subtitles])
        #expect(none[1].panes == [.video, .audio, .subtitles])
        #expect(none.last?.panes == [.modules, module])
    }

    /// What playback measured stays with its row when rows are removed or dragged, until the next read, and shows only
    /// while the entry holds the type it was taken for, e.g. not while playback's list is reordered through MCP.
    @Test func statisticsFollowTheirRows() throws {
        let editor = try start(#"[{"type": "blur"}, {"type": "denoise"}, {"type": "blur"}]"#)
        func measured(_ type: String, _ time: Int) -> NodeEntryStatistics {
            NodeEntryStatistics(type: type, isRunning: true, timePerFrame: .milliseconds(time))
        }
        func times() -> [Duration?] { editor.nodes.indices.map { editor.statistics(at: $0)?.timePerFrame } }
        editor.update(statistics: [0: measured("blur", 1), 1: measured("denoise", 2), 2: measured("blur", 3)])
        editor.move(fromOffsets: [0], toOffset: 3)
        #expect(times() == [.milliseconds(2), .milliseconds(3), .milliseconds(1)])
        editor.remove(at: 0)
        #expect(times() == [.milliseconds(3), .milliseconds(1)])
        editor.update(statistics: [0: measured("denoise", 2)])
        #expect(times() == [nil, nil], "Of another type, or none yet")
    }

    /// Every kind of parameter, expanded, and a row of a type no module offers lay out.
    @Test func rowsLayOut() throws {
        let editor = try start(#"[{"type": "blur"}, {"type": "vs"}, {"type": "gone"}]"#)
        editor.update(statistics: [
            0: NodeEntryStatistics(type: "blur", timePerFrame: .milliseconds(3), retimedFrameRate: 59.94, skipReasons: ["error"]),
            1: NodeEntryStatistics(type: "vs", bypassReason: "no frame within 1"),
        ])
        for selection in [0, 1] {
            editor.selection = selection
            let host = NSHostingView(rootView: Form { NodeListSection(editor: editor, catalog: nil) }.formStyle(.grouped))
            host.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
            host.layoutSubtreeIfNeeded()
            #expect(host.fittingSize.height > 0)
        }
    }
}

// MARK: The file

extension NodeListEditorTests {
    var text: String {
        get throws { try String(contentsOf: fileURL, encoding: .utf8) }
    }

    /// An edit changes only its entry's member: comments in the list, keys no parameter takes, and another entry's
    /// invalid value stay as written; a comment moves with its entry.
    @Test func editsKeepTheRestOfTheList() throws {
        let editor = try start("""
        [
            // Faces
            {"type": "dev.up.scale", "note": "mine", "mode": "fast"},
            // {"type": "old"},
            {"type": "dev.up.scale", "mode": "Bset"} // typo
        ]
        """, types: [Self.upscale], graph: .display)
        let before = try text
        editor[string: 0, parameter: "mode"] = "best"
        #expect(try text == before.replacing(#""mode": "fast""#, with: #""mode": "best""#))
        #expect(editor.model.settings.issues == [.invalidParts("render.display-nodes", parts: ["[1].mode"])])
        editor.move(at: 0, by: 1)
        #expect(try text.contains("""
            // {"type": "old"},
            {"type": "dev.up.scale", "mode": "Bset"}, // typo
            // Faces
            {"type": "dev.up.scale", "note": "mine", "mode": "best"}
        """))
    }

    /// A list with an entry it does not take shows none of them: nothing is written over it, and the section says why.
    @Test func anInvalidListIsLeftAlone() throws {
        let editor = try start(#"[{"type": "dev.up.scale"}, {"typ": "gone"}]"#, types: [Self.upscale], graph: .display)
        let before = try text
        #expect(editor.isInvalid && !editor.canEdit && editor.isOffered)
        #expect(editor.model.canEdit, "The other settings can be")
        editor.add(Self.upscale)
        #expect(try text == before)
        #expect(editor.selection == nil)
        #expect(editor.model.errorMessage != nil)
        let host = NSHostingView(rootView: Form { NodeListSection(editor: editor, catalog: nil) }.formStyle(.grouped))
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.height > 0)
    }

    /// What another editor saved a moment ago, before the window read it, stays: an entry goes after those, and an edit
    /// of a row that is no longer where it shows does nothing.
    @Test func editsKeepWhatWasJustSaved() throws {
        let editor = try start(#"[{"type": "blur"}]"#)
        let saved = #"{"render.frame-nodes": [{"type": "vs"}, {"type": "blur", "radius": 5}]}"#
        try saved.write(to: fileURL, atomically: true, encoding: .utf8)
        editor[isOn: 0] = false
        #expect(try text == saved)
        #expect(playerTypes == ["vs", "blur"], "Shown at once")
        try #"{"render.frame-nodes": [{"type": "denoise"}]}"#.write(to: fileURL, atomically: true, encoding: .utf8)
        editor.add(Self.blur)
        #expect(playerTypes == ["denoise", "blur"])
        #expect(editor.selection == 1)
        try #"{"render.frame-nodes": []}"#.write(to: fileURL, atomically: true, encoding: .utf8)
        editor.remove(at: 0)
        #expect(playerTypes.isEmpty)
        #expect(editor.selection == 1, "Not moved with rows that were not")
    }

    /// A slider writes only its parameter: what was saved while it moved stays.
    @Test func aSliderKeepsWhatWasSavedMeanwhile() async throws {
        let editor = try start(#"[{"type": "blur"}, {"type": "vs"}]"#)
        editor[number: 0, parameter: "radius"] = 4
        try #"{"render.frame-nodes": [{"type": "blur", "sharp": true}, {"type": "vs", "script": "a.vpy"}]}"#
            .write(to: fileURL, atomically: true, encoding: .utf8)
        try await #require(editor.model.sliderWrite).value
        #expect(try text == #"{"render.frame-nodes": [{"type": "blur", "sharp": true, "radius": 4}, {"type": "vs", "script": "a.vpy"}]}"#)
    }

    /// Moved from under the slider, its row's value is not written to another.
    @Test func aSliderOfARowThatLeftWritesNothing() async throws {
        let editor = try start(#"[{"type": "denoise"}, {"type": "blur"}]"#)
        editor[number: 1, parameter: "radius"] = 4
        let saved = #"{"render.frame-nodes": [{"type": "blur"}, {"type": "blur"}]}"#
        try saved.write(to: fileURL, atomically: true, encoding: .utf8)
        try await #require(editor.model.sliderWrite).value
        #expect(try text == saved)
        #expect(editor[number: 1, parameter: "radius"] == 2)
    }
}

// MARK: Problems

extension NodeListEditorTests {
    /// `problem` in English.
    func message(_ editor: NodeListEditor, _ index: Int) -> String? {
        editor.problem(at: index).map { Localization.resolve($0.message, "en") }
    }

    /// Why an entry that is on has no effect; one with a node that runs works, whatever it leaves out.
    @Test func problemsSayWhyAnEntryHasNoEffect() throws {
        let editor = try start(#"[{"type": "dev.up.scale"}]"#, types: [Self.upscale], graph: .display)
        #expect(editor.problem(at: 0) == nil, "Nothing plays")
        func problem(_ statistics: NodeEntryStatistics) -> String? {
            editor.update(statistics: [0: statistics])
            return message(editor, 0)
        }
        let type = "dev.up.scale"
        #expect(problem(NodeEntryStatistics(type: type, hooks: ["main"], isRunning: true, skipReasons: ["not needed"])) == nil)
        let nothingRuns = problem(NodeEntryStatistics(type: type, hooks: ["main"], skipReasons: ["not needed", "linear is not available"]))
        #expect(nothingRuns?.hasPrefix("No effect right now") == true)
        #expect(editor.problem(at: 0)?.detail == "not needed\nlinear is not available", "The engine's words stay available")
        #expect(problem(NodeEntryStatistics(type: type, skipReasons: ["line 3: syntax"])) == "Skipped: line 3: syntax", "It made no nodes")
        #expect(problem(NodeEntryStatistics(type: type, hooks: ["main"], bypassReason: "took 50.0 ms"))
            == "Bypassed for now: too slow for this video. Flow tries again by itself; lighter settings may help.")
        #expect(editor.problem(at: 0)?.detail == "took 50.0 ms")
        var plain = Self.upscale
        plain.parameters = []
        controller.publish(.renderNodeTypes, [plain])
        #expect(message(editor, 0) == "Bypassed for now: too slow for this video. Flow tries again by itself.", "No settings to change")
        editor[isOn: 0] = false
        #expect(editor.problem(at: 0) == nil, "Turned off")
    }

    /// A Frame Graph node is bypassed for more than time, e.g. a script error: the reason shows.
    @Test func frameNodesShowWhyTheyWereBypassed() throws {
        let editor = try start(#"[{"type": "blur"}]"#)
        editor.update(statistics: [0: NodeEntryStatistics(type: "blur", bypassReason: "Python exception")])
        #expect(message(editor, 0) == "Bypassed: Python exception")
    }

    /// An entry no module offers says so, on or off, and names its module if that is turned off; it can be removed.
    @Test func unregisteredEntriesNameTheirModule() throws {
        let editor = try start(#"[{"type": "dev.up.scale", "bypass": true}, {"type": "dev.upper.x"}]"#, types: [], graph: .display)
        var modules = Self.modules
        modules[2].isDisabled = true
        controller.publish(.modulesList, modules)
        #expect(message(editor, 0) == "Unavailable: Up is turned off. Turn it on in Modules.")
        #expect(message(editor, 1)?.hasPrefix("Unavailable: no module offers this node.") == true, "Not a type of dev.up")
        #expect(try Localization.resolve(#require(editor.problem(at: 0)?.message), "zh-Hant") == "無法使用：Up 已關閉。請在「模組」中開啟。")
        editor.remove(at: 0)
        #expect(controller.value(of: .renderDisplayNodes).map { $0["type"] } == [.string("dev.upper.x")])
    }
}
