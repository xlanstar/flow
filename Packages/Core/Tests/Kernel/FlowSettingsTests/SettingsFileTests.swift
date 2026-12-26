@testable import FlowSettings
import FlowController
import FlowPlayerAPI
import FlowSettingsAPI
import Foundation
import Testing

/// Each test has its own directory under the temporary directory.
@MainActor
final class SettingsFileTests {
    let directory = URL.temporaryDirectory.appending(path: "FlowSettingsTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    let controller = PlayerController()
    lazy var settings = SettingsFile(directory: directory, sink: controller)
    var fileURL: URL { directory.appending(path: "settings.json") }
    var bindingsURL: URL { directory.appending(path: "input.conf") }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    func write(_ text: String, to url: URL? = nil, atomically: Bool = true) throws {
        let url = url ?? fileURL
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if atomically {
            try text.write(to: url, atomically: true, encoding: .utf8)
        } else {
            // In place, as `>` in a shell: the file keeps its inode.
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: 0)
            try handle.write(contentsOf: Data(text.utf8))
            try handle.close()
        }
    }

    /// Waits for the watcher; fails after 3 s.
    func eventually(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<300 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition(), sourceLocation: sourceLocation)
    }

    @Test func appliesTheFileAtStart() throws {
        try write("""
        // Quieter by default.
        {
            "audio.volume": 60, // percent
            "playback.rate": 1.25,
            "audio.normalize": true,
        }
        """)
        settings.start()
        defer { settings.stop() }
        #expect(controller.value(of: .audioVolume) == 60)
        #expect(controller.value(of: .playbackRate) == 1.25)
        #expect(controller.value(of: .audioNormalize))
        #expect(settings.issues.isEmpty)
        #expect(settings.fileURL == fileURL)
    }

    @Test func appliesOnlyThroughItsSink() throws {
        try write(#"{"audio.volume": 60}"#)
        try write("SPACE pause", to: bindingsURL)
        let sink = RecordingSink()
        let settings = SettingsFile(directory: directory, sink: sink)
        settings.start()
        defer { settings.stop() }
        #expect(sink.settings == [["audio.volume": .int(60)]])
        #expect(sink.bindings == ["SPACE pause"])
        #expect(settings.value(ofSetting: "audio.volume") == .double(60))
    }

    @Test func createsTheDirectoryAndStartsWithDefaults() {
        settings.start()
        defer { settings.stop() }
        #expect(FileManager.default.fileExists(atPath: directory.path))
        #expect(controller.value(of: .audioVolume) == 100)
        #expect(settings.issues.isEmpty)
    }

    @Test func reportsWhatItCannotApplyAndAppliesTheRest() throws {
        try write("""
        {
          "no.such": 1,
          "playback.paused": true,
          "playback.position": 3,
          "audio.volume": "loud",
          "audio.mute": [true],
          "video.rotate": 45,
          "playback.rate": 2,
        }
        """)
        settings.start()
        defer { settings.stop() }
        #expect(settings.issues == [
            .unknownSetting("no.such"), .notSavable("playback.paused"), .notSavable("playback.position"),
            .invalidValue("audio.volume"), .invalidValue("audio.mute"), .invalidValue("video.rotate"),
        ])
        #expect(controller.value(of: .playbackRate) == 2)
        #expect(controller.value(of: .videoRotate) == 0)
    }

    @Test func editsApplyLive() async throws {
        try write(#"{"audio.volume": 50}"#)
        settings.start()
        defer { settings.stop() }
        try controller.set(.audioVolume, to: 20)
        // Saved by renaming a new file over the old one, as most editors do.
        try write(#"{"audio.volume": 70}"#)
        try await eventually { controller.value(of: .audioVolume) == 70 }
        // Written in place.
        try write(#"{"audio.volume": 80}"#, atomically: false)
        try await eventually { controller.value(of: .audioVolume) == 80 }
        try FileManager.default.removeItem(at: fileURL)
        try await eventually { controller.value(of: .audioVolume) == 100 }
        // Created again after the delete.
        try write(#"{"audio.volume": 30}"#)
        try await eventually { controller.value(of: .audioVolume) == 30 }
    }

    @Test func syntaxErrorsKeepThePreviousSettings() async throws {
        try write(#"{"audio.volume": 50}"#)
        settings.start()
        defer { settings.stop() }
        try write("{\n  \"audio.volume\": 40\n  \"audio.mute\": true\n}")
        try await eventually { !settings.issues.isEmpty }
        #expect(settings.issues == [.syntax(line: 3, column: 3, detail: "expected “,” or “}”")])
        #expect(controller.value(of: .audioVolume) == 50)
        try write(#"{"audio.volume": 40}"#)
        try await eventually { controller.value(of: .audioVolume) == 40 }
        #expect(settings.issues.isEmpty)
    }

    /// Decoded leniently, an edit would write U+FFFD over the bytes.
    @Test func filesThatAreNotUTF8AreLeftAsTheyAre() throws {
        try write("")
        let latin1 = { (text: String) in try #require(text.data(using: .isoLatin1)) }
        let (file, bindings) = try (latin1("// é\n{\"audio.volume\": 60}"), latin1("# é\nSPACE pause"))
        try file.write(to: fileURL)
        try bindings.write(to: bindingsURL)
        settings.start()
        defer { settings.stop() }
        #expect(settings.issues == [
            .unreadable(file: "settings.json", detail: "not valid UTF-8"), .unreadable(file: "input.conf", detail: "not valid UTF-8"),
        ])
        #expect(throws: SettingsError.fileHasErrors("settings.json")) { try settings.set(setting: "audio.volume", to: .double(50)) }
        #expect(throws: SettingsError.fileHasErrors("settings.json")) { try settings.update(list: "render.frame-nodes") { _ in [] } }
        #expect(throws: SettingsError.fileHasErrors("settings.json")) {
            try SettingsFile.rewrite(in: directory) { _ in [("audio.volume", .double(50))] }
        }
        let key = try #require(KeyChord(parsing: "SPACE"))
        #expect(throws: SettingsError.fileHasErrors("input.conf")) { try settings.resetBinding(key) }
        #expect(try Data(contentsOf: fileURL) == file)
        #expect(try Data(contentsOf: bindingsURL) == bindings)
    }

    @Test func bindingsFollowInputConf() async throws {
        try write("m ignore\nx\nMeta+r cycle video.rotate\n", to: bindingsURL)
        settings.start()
        defer { settings.stop() }
        #expect(settings.bindingsURL == bindingsURL)
        #expect(settings.issues == [.invalidBindings(lines: [2])])
        #expect(!controller.bindings.contains { $0.key == KeyChord("m") })
        #expect(controller.bindings.last?.command == InputCommand("cycle", ["video.rotate"]))
        try write("m add audio.volume 1\n", to: bindingsURL, atomically: false)
        try await eventually { controller.bindings.first { $0.key == KeyChord("m") }?.command.name == "add" }
        #expect(settings.issues.isEmpty)
        try FileManager.default.removeItem(at: bindingsURL)
        try await eventually { controller.bindings == PlayerController().bindings }
    }

    @Test func settingWritesTheFileKeepingComments() throws {
        try write("{\n    // mine\n    \"audio.volume\": 50,\n}\n")
        settings.start()
        defer { settings.stop() }
        try settings.set(setting: "audio.volume", to: .double(150))
        try settings.set(setting: "video.rotate", to: .int(-90))
        #expect(try String(contentsOf: fileURL, encoding: .utf8) == "{\n    // mine\n    \"audio.volume\": 100,\n    \"video.rotate\": 270\n}\n")
        // Applied at once, not after the watcher.
        #expect(settings.value(ofSetting: "audio.volume") == .double(100))
        #expect(controller.value(of: .videoRotate) == 270)
    }

    @Test func settingCreatesTheFile() throws {
        settings.start()
        defer { settings.stop() }
        #expect(settings.value(ofSetting: "audio.mute") == nil)
        try settings.set(setting: "audio.mute", to: .bool(true))
        #expect(try String(contentsOf: fileURL, encoding: .utf8) == "{\n    \"audio.mute\": true\n}\n")
        #expect(settings.value(ofSetting: "audio.mute") == .bool(true))
        #expect(settings.properties.map(\.name) == controller.properties.filter(\.isSavable).map(\.name))
    }

    @Test func settingRefusesWhatItCannotWrite() throws {
        try write("{\"audio.volume\": }")
        settings.start()
        defer { settings.stop() }
        #expect(throws: SettingsError.notSavable("playback.paused")) { try settings.set(setting: "playback.paused", to: .bool(true)) }
        #expect(throws: SettingsError.invalidValue("video.rotate")) { try settings.set(setting: "video.rotate", to: .int(45)) }
        #expect(throws: SettingsError.invalidValue("audio.mute")) { try settings.set(setting: "audio.mute", to: .int(1)) }
        #expect(throws: SettingsError.fileHasErrors("settings.json")) { try settings.set(setting: "audio.mute", to: .bool(true)) }
        #expect(try String(contentsOf: fileURL, encoding: .utf8) == "{\"audio.volume\": }")
    }

    @Test func settingWritesThroughALink() throws {
        let target = directory.appending(path: "dotfiles/settings.json")
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "{}".write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: fileURL, withDestinationURL: target)
        settings.start()
        defer { settings.stop() }
        try settings.set(setting: "audio.mute", to: .bool(true))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: fileURL.path) == target.path)
        #expect(try String(contentsOf: target, encoding: .utf8).contains("\"audio.mute\": true"))
    }

    /// What a release renamed moves before the file is read, comments kept, through a link.
    @Test func rewritingEditsTheFileBeforeItIsRead() throws {
        let target = directory.appending(path: "dotfiles/settings.json")
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "{\n    // mine\n    \"old\": 2,\n    \"audio.mute\": true\n}\n".write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: fileURL, withDestinationURL: target)
        var read: [String: PropertyValue] = [:]
        try SettingsFile.rewrite(in: directory) { values in
            read = values
            return [("new", values["old"]), ("old", nil)]
        }
        #expect(read == ["old": .int(2), "audio.mute": .bool(true)])
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: fileURL.path) == target.path)
        #expect(try String(contentsOf: target, encoding: .utf8) == "{\n    // mine\n    \"audio.mute\": true,\n    \"new\": 2\n}\n")
    }

    @Test func rewritingLeavesAFileItCannotEdit() throws {
        try SettingsFile.rewrite(in: directory) { _ in
            Issue.record("No file to edit")
            return []
        }
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        try write("{\"old\": }")
        #expect(throws: SettingsError.fileHasErrors("settings.json")) { try SettingsFile.rewrite(in: directory) { _ in [("old", nil)] } }
        try write(#"{"old": 1}"#)
        #expect(throws: SettingsError.invalidValue("new")) {
            try SettingsFile.rewrite(in: directory) { _ in [("old", nil), ("new", .double(.nan))] }
        }
        #expect(try String(contentsOf: fileURL, encoding: .utf8) == #"{"old": 1}"#)
    }

    /// A property registered after the file applied, e.g. by a module, gets its setting without the file being applied
    /// again.
    @Test func revalidatingFollowsRegistrations() throws {
        try write(#"{"late.level": 3}"#)
        let sink = RecordingSink()
        let settings = SettingsFile(directory: directory, sink: sink)
        settings.start()
        defer { settings.stop() }
        #expect(settings.issues == [.unknownSetting("late.level")])
        sink.properties.append(PropertyDescriptor(PropertyKey<Int>("late.level"), default: 1, savable: true, summary: "Late."))
        settings.revalidate()
        #expect(settings.issues.isEmpty)
        #expect(settings.value(ofSetting: "late.level") == .int(3))
        #expect(sink.settings == [["late.level": .int(3)]])
    }

    @Test func bindingEditsInputConfKeepingTheRest() throws {
        try write("# mine\nRIGHT   seek 10   # ten\nm cycle audio.mute", to: bindingsURL)
        settings.start()
        defer { settings.stop() }
        try settings.bind(KeyChord("RIGHT"), to: InputCommand("seek", ["30"]))
        try settings.bind(KeyChord("r", meta: true), to: InputCommand("cycle", ["video.rotate"]))
        try settings.bind(KeyChord("SPACE"), to: InputCommand("ignore"))
        #expect(try String(contentsOf: bindingsURL, encoding: .utf8)
            == "# mine\nRIGHT   seek 30   # ten\nm cycle audio.mute\nMeta+r cycle video.rotate\nSPACE ignore\n")
        #expect(controller.bindings.contains(InputBinding(KeyChord("RIGHT"), InputCommand("seek", ["30"]))))
        #expect(controller.bindings.last == InputBinding(KeyChord("r", meta: true), InputCommand("cycle", ["video.rotate"])))
        #expect(!controller.bindings.contains { $0.key == KeyChord("SPACE") })

        try settings.resetBinding(KeyChord("SPACE"))
        try settings.resetBinding(KeyChord("RIGHT"))
        #expect(try String(contentsOf: bindingsURL, encoding: .utf8) == "# mine\nm cycle audio.mute\nMeta+r cycle video.rotate\n")
        #expect(settings.defaultBindings == controller.defaultBindings)
        for key in [KeyChord("SPACE"), KeyChord("RIGHT")] {
            #expect(controller.bindings.first { $0.key == key } == controller.defaultBindings.first { $0.key == key })
        }
    }

    @Test func bindingCreatesInputConfAndRefusesWhatItCannotWrite() throws {
        settings.start()
        defer { settings.stop() }
        try settings.bind(KeyChord("x"), to: InputCommand("stop"))
        #expect(try String(contentsOf: bindingsURL, encoding: .utf8) == "x stop\n")
        #expect(throws: SettingsError.invalidBinding("# stop")) { try settings.bind(KeyChord("#"), to: InputCommand("stop")) }
        let separator = InputCommand("set", ["sub.font", "a\u{2028}b"])
        #expect(throws: SettingsError.invalidBinding("y \(separator)")) { try settings.bind(KeyChord("y"), to: separator) }
        #expect(try String(contentsOf: bindingsURL, encoding: .utf8) == "x stop\n")
        // Words with spaces or a leading `#` are quoted, so the line reads back as the binding.
        let quoted = InputCommand("set", ["sub.font", "#1 \"a\\b\""])
        try settings.bind(KeyChord("x"), to: quoted)
        #expect(try String(contentsOf: bindingsURL, encoding: .utf8) == ##"x set sub.font "#1 \"a\\b\"""## + "\n")
        #expect(controller.bindings.last == InputBinding(KeyChord("x"), quoted))
    }

    @Test func bindingWritesThroughALink() throws {
        let target = directory.appending(path: "dotfiles/input.conf")
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "".write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: bindingsURL, withDestinationURL: target)
        settings.start()
        defer { settings.stop() }
        try settings.bind(KeyChord("x"), to: InputCommand("stop"))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: bindingsURL.path) == target.path)
        #expect(try String(contentsOf: target, encoding: .utf8) == "x stop\n")
    }

    /// The watcher's read taken before an edit and applied after it would undo the edit; a read after it applies.
    @Test func aReadOlderThanAnEditIsDropped() throws {
        try write(#"{"audio.volume": 50}"#)
        settings.start()
        defer { settings.stop() }
        try write(#"{"audio.volume": 70}"#)
        let (stale, writes) = settings.readForWatcher()
        try settings.set(setting: "audio.volume", to: .int(80))
        settings.applyRead(stale, writesBefore: writes)
        #expect(settings.value(ofSetting: "audio.volume") == .double(80))
        #expect(controller.value(of: .audioVolume) == 80)
        try write(#"{"audio.volume": 60}"#)
        let (current, writesNow) = settings.readForWatcher()
        settings.applyRead(current, writesBefore: writesNow)
        #expect(controller.value(of: .audioVolume) == 60)
    }

    @Test func externalEditsReachTheValues() async throws {
        settings.start()
        defer { settings.stop() }
        try write(#"{"playback.rate": 1.5}"#)
        try await eventually { settings.value(ofSetting: "playback.rate") == .double(1.5) }
    }
}

// MARK: Objects

extension SettingsFileTests {
    static let blur = PlayerNodeType(
        id: "blur",
        title: "Blur",
        runtime: "mock-frame",
        parameters: [NodeParameter(name: "radius", title: "Radius", kind: .number(1...8, isInteger: true), defaultValue: .int(2))]
    )

    /// Parameters of the wrong kind take their defaults and are listed; the rest of the list applies.
    @Test func frameNodesListInvalidParameters() throws {
        try write(#"{"render.frame-nodes": [{"type": "blur", "radius": "big"}, {"type": "gone", "x": 1}]}"#)
        settings.start()
        defer { settings.stop() }
        // No module offers `blur` yet: entries stay as written.
        #expect(settings.issues.isEmpty)
        #expect(controller.value(of: .renderFrameNodes).map(\.keys) == [["type", "radius", "bypass"], ["type", "x", "bypass"]])
        controller.publish(.renderNodeTypes, [Self.blur])
        settings.revalidate()
        #expect(settings.issues == [.invalidParts("render.frame-nodes", parts: ["[0].radius"])])
        let first = try #require([PropertyObject](propertyValue: settings.value(ofSetting: "render.frame-nodes") ?? .null)?.first)
        #expect(first == ["type": .string("blur"), "radius": .int(2), "bypass": .bool(false)])
    }

    @Test func settingFrameNodesWritesOnePerLine() throws {
        try write("{\n  \"audio.mute\": true\n}\n")
        settings.start()
        defer { settings.stop() }
        controller.publish(.renderNodeTypes, [Self.blur])
        try settings.set(setting: "render.frame-nodes", to: .array([.object(["type": .string("blur"), "radius": .int(30)])]))
        #expect(try String(contentsOf: fileURL, encoding: .utf8) == """
        {
          "audio.mute": true,
          "render.frame-nodes": [
            {"type": "blur", "radius": 8, "bypass": false}
          ]
        }

        """)
        #expect(controller.value(of: .renderFrameNodes).first?["radius"] == .int(8))
    }

    /// Only the member changes: another entry's invalid value and the comments stay, and so does the issue.
    @Test func updatingAListKeepsTheRest() throws {
        let text = """
        {
            "render.frame-nodes": [
                // Soft
                {"type": "blur", "radius": 3},
                {"type": "blur", "radius": "big"} // fix me
            ]
        }
        """
        try write(text)
        controller.publish(.renderNodeTypes, [Self.blur])
        settings.start()
        defer { settings.stop() }
        try settings.update(list: "render.frame-nodes") { entries in
            #expect(entries.map { $0["radius"] } == [.int(3), .string("big")], "As written")
            return [.kept(0, changes: ["bypass": .bool(true)]), .kept(1)]
        }
        #expect(try String(contentsOf: fileURL, encoding: .utf8) == text.replacing("\"radius\": 3}", with: "\"radius\": 3, \"bypass\": true}"))
        #expect(settings.issues == [.invalidParts("render.frame-nodes", parts: ["[1].radius"])])
        #expect(controller.value(of: .renderFrameNodes).map { $0["bypass"] } == [.bool(true), .bool(false)])
    }

    /// An entry no list takes hides the others: an update writes nothing over them.
    @Test(arguments: [#"[{"type": "blur"}, {"typ": "gone"}]"#, #"[{"type": "blur"}, 1]"#, #""blur""#])
    func updatingRefusesAnInvalidList(list: String) throws {
        let text = #"{"render.frame-nodes": \#(list)}"#
        try write(text)
        settings.start()
        defer { settings.stop() }
        #expect(settings.value(ofSetting: "render.frame-nodes") == nil)
        #expect(throws: SettingsError.invalidValue("render.frame-nodes")) {
            try settings.update(list: "render.frame-nodes") { _ in [.new(["type": .string("blur")])] }
        }
        #expect(throws: SettingsError.invalidValue("render.frame-nodes"), "Nor one that makes it invalid") {
            try write(#"{"render.frame-nodes": []}"#)
            try settings.update(list: "render.frame-nodes") { _ in [.new(["x": .int(1)])] }
        }
        #expect(try String(contentsOf: fileURL, encoding: .utf8) == #"{"render.frame-nodes": []}"#)
    }

    /// The edit sees what another editor saved a moment ago, before the watcher; without an edit that is applied.
    @Test func updatingReadsTheFileAgain() throws {
        try write(#"{"render.frame-nodes": [{"type": "a"}]}"#)
        settings.start()
        defer { settings.stop() }
        try write(#"{"render.frame-nodes": [{"type": "b"}, {"type": "a"}]}"#)
        try settings.update(list: "render.frame-nodes") { entries in
            #expect(entries.count == 2)
            return nil
        }
        #expect(controller.value(of: .renderFrameNodes).map { $0["type"] } == [.string("b"), .string("a")])
    }
}

/// Records what `SettingsFile` applies and rejects nothing.
@MainActor
private final class RecordingSink: SettingsSink {
    var properties = PlayerController().properties
    var settings: [[String: PropertyValue]] = []
    var bindings: [String] = []
    var defaultBindings: [InputBinding] = []

    func replaceUserSettings(_ values: [String: PropertyValue]) -> [PropertyError] {
        settings.append(values)
        return []
    }

    func replaceUserBindings(_ text: String) -> [Int] {
        bindings.append(text)
        return []
    }
}
