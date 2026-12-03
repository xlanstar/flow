@testable import FlowVapourSynth
import FlowModuleAPI
import FlowModuleUI
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import Testing

/// Imported scripts in the module's storage, the node type that reads them, and the tab's list.
@MainActor
final class VapourSynthScriptsTests {
    let storage = TemporaryModuleStorage()
    let source = FileManager.default.temporaryDirectory.appending(path: "VapourSynthScriptsTests-\(UUID())", directoryHint: .isDirectory)
    lazy var scripts = VapourSynthScripts(storage: storage)

    init() throws {
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: source)
        try? FileManager.default.removeItem(at: storage.url)
    }

    func file(_ name: String, _ contents: String = "video_in.set_output()") throws -> URL {
        let url = source.appending(path: name)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    @Test func importsListsReplacesAndRemoves() throws {
        #expect(try scripts.importScript(from: file("b.vpy")) == "b.vpy")
        try scripts.importScript(from: file("a 10.vpy"))
        try scripts.importScript(from: file("a 9.VPY"))
        #expect(try scripts.refresh() == ["a 9.VPY", "a 10.vpy", "b.vpy"])

        try scripts.importScript(from: file("b.vpy", "video_in.std.Invert().set_output()"))
        #expect(try scripts.script(named: "b.vpy") == VapourSynthScript(source: "video_in.std.Invert().set_output()", name: "b.vpy"))

        try scripts.remove("b.vpy")
        #expect(try scripts.refresh() == ["a 9.VPY", "a 10.vpy"])
    }

    @Test func rejectsWhatIsNotAnImportedScript() throws {
        #expect(throws: VapourSynthError.notAScript("notes.txt")) { try scripts.importScript(from: file("notes.txt")) }
        #expect(throws: VapourSynthError.noScript) { try scripts.script(named: "") }
        #expect(throws: VapourSynthError.scriptNotImported("gone.vpy")) { try scripts.script(named: "gone.vpy") }
        #expect(throws: VapourSynthError.scriptNotImported("../x.vpy")) { try scripts.script(named: "../x.vpy") }
        #expect(throws: VapourSynthError.noStorage) { try VapourSynthScripts(storage: nil).refresh() }
    }

    @Test func scriptTypeMakesAFrameNodeOfTheScript() throws {
        try scripts.importScript(from: file("deint.vpy", "video_in.std.SeparateFields().set_output()"))
        let type = VapourSynthScriptType(scripts: scripts)
        #expect(type.parameterProblem == nil)
        let parameter = try #require(type.parameters.first)
        #expect(type.parameters.count == 1)
        #expect(parameter.name == "script")
        #expect(parameter.kind == .file(extensions: ["vpy"]))
        #expect(parameter.defaultValue == .string(""))
        #expect(String(localized: parameter.title) == "Script")
        #expect(String(localized: type.title) == "VapourSynth Script")
        #expect(String(localized: .vapourSynth("VapourSynth Script", locale: Locale(identifier: "zh-Hant"))) == "VapourSynth 腳本")

        let nodes = try type.make(["script": .string("deint.vpy")])
        let node = try #require(nodes.first as? VapourSynthFilterNode)
        #expect(nodes.count == 1)
        #expect(node.descriptor.placement == .frame)
        #expect(node.runtime == VSRuntime.runtimeID)
        #expect(node.script == VapourSynthScript(source: "video_in.std.SeparateFields().set_output()", name: "deint.vpy"))
        #expect(throws: VapourSynthError.noScript) { try type.make(["script": .string("")]) }
    }

    @Test func tabListsImportsAndRemovesScripts() throws {
        let model = VapourSynthModel(components: RecordingComponentRegistrar(), scripts: scripts) { _ throws(VapourSynthUnavailable) in
            throw .notInstalled(searched: [])
        }
        #expect(model.scriptNames.isEmpty, "Empty until listed")
        // render.node-types lists the names: refreshed after each change, and only then.
        let changes = Changes()
        let nodeFilesChanged = NodeFilesChangedAction { changes.count += 1 }
        try model.importScripts([file("one.vpy"), file("two.txt"), file("three.vpy")], nodeFilesChanged: nodeFilesChanged)
        #expect(model.scriptNames == ["one.vpy", "three.vpy"])
        #expect(model.scriptError == VapourSynthError.notAScript("two.txt").description)
        #expect(changes.count == 1)

        model.isShowingScriptError = false
        model.removeScript("one.vpy", nodeFilesChanged: nodeFilesChanged)
        #expect(model.scriptNames == ["three.vpy"])
        #expect(model.scriptError == nil)
        #expect(changes.count == 2)
        model.reloadScripts(nodeFilesChanged: nodeFilesChanged)
        #expect(changes.count == 2, "Nothing changed on disk")
    }
}

@MainActor
private final class Changes {
    var count = 0
}
