@testable import FlowUI
import FlowController
import FlowPlayerAPI
import FlowSettings
import FlowSettingsAPI
import Foundation
import Testing

/// The Shortcuts tab edits input.conf through `UserSettings` and shows what it changed (UI-07).
@MainActor
final class ShortcutTests {
    let directory = URL.temporaryDirectory.appending(path: "FlowShortcutTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    let controller = PlayerController(vocabulary: .flowUI)
    lazy var settings = SettingsFile(directory: directory, sink: controller)
    var bindingsURL: URL { directory.appending(path: "input.conf") }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    func start(_ text: String?) throws -> SettingsModel {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let text { try text.write(to: bindingsURL, atomically: true, encoding: .utf8) }
        settings.start()
        return SettingsModel(settings: settings, player: controller)
    }

    var shortcuts: [Shortcut] {
        Shortcut.list(bindings: controller.bindings, defaults: settings.defaultBindings)
    }

    func shortcut(_ key: String) throws -> Shortcut {
        let chord = try #require(KeyChord(parsing: key))
        return try #require(shortcuts.first { $0.key == chord })
    }

    @Test func listsTheDefaultsAsInputConfLeavesThem() throws {
        _ = try start("RIGHT seek 10\nm ignore\nMeta+r cycle video.rotate\n")
        #expect(shortcuts.count == controller.defaultBindings.count + 1)
        #expect(try shortcut("SPACE").origin == .standard)
        #expect(try shortcut("RIGHT") == Shortcut(key: KeyChord("RIGHT"), command: InputCommand("seek", ["10"]), origin: .changed))
        #expect(try shortcut("m") == Shortcut(key: KeyChord("m"), command: InputCommand("cycle", ["audio.mute"]), origin: .removed))
        #expect(shortcuts.last == Shortcut(key: KeyChord("r", meta: true), command: InputCommand("cycle", ["video.rotate"]), origin: .added))
        // The frontend's keys are defaults too.
        #expect(try shortcut("f").origin == .standard)
    }

    @Test func editsWriteInputConfKeepingTheRest() throws {
        let model = try start("# mine\nRIGHT seek 10 # ten\n")
        model.bind(KeyChord("RIGHT"), to: InputCommand("seek", ["30"]))
        try model.remove(shortcut("m"))
        model.bind(KeyChord("x"), to: InputCommand("stop"))
        #expect(try String(contentsOf: bindingsURL, encoding: .utf8) == "# mine\nRIGHT seek 30 # ten\nm ignore\nx stop\n")
        try model.remove(shortcut("x"))
        model.resetBinding(KeyChord("m"))
        model.resetBinding(KeyChord("RIGHT"))
        #expect(try String(contentsOf: bindingsURL, encoding: .utf8) == "# mine\n")
        #expect(shortcuts.allSatisfy { $0.origin == .standard })
        #expect(model.errorMessage == nil)
    }

    @Test func issuesGoToTheirTab() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try #"{"no.such": 1}"#.write(to: directory.appending(path: "settings.json"), atomically: true, encoding: .utf8)
        let model = try start("nonsense\n")
        #expect(model.bindingsIssues == [.invalidBindings(lines: [1])])
        #expect(model.settingsFileIssues == [.unknownSetting("no.such")])
        #expect(model.canEditBindings, "Lines that do not parse stay")
    }

    @Test(arguments: [
        ("Meta+r", true), ("SPACE", true), (" m ", true), ("#", false), ("Hyper+r", false), ("ab", false), ("", false),
    ])
    func draftKeys(text: String, valid: Bool) {
        #expect((ShortcutDraft(key: text, command: "").keyChord != nil) == valid)
    }

    @Test func draftCommandsFollowTheCatalog() {
        let commands = controller.commands
        func check(_ text: String) -> ShortcutDraft.Command? {
            ShortcutDraft(key: "", command: text).checkCommand(in: commands)
        }
        #expect(check("  ") == nil)
        #expect(check("seek 5 absolute") == .valid(InputCommand("seek", ["5", "absolute"])))
        #expect(check("ignore") == .valid(.ignore))
        #expect(check("frobnicate") == .unknown("frobnicate"))
        #expect(check("seek") == .invalidArguments(name: "seek", usage: "seek <seconds> [relative|absolute] [exact|keyframe]"))
        #expect(check(#"set sub.track "no" # off"#) == .valid(InputCommand("set", ["sub.track", "no"])))
        #expect(check(#"set sub.track "a b"#) == nil, "An unclosed quote does not parse")
        #expect(check("set sub.track") == .invalidArguments(name: "set", usage: "set <property> <value>"))
    }

    @Test func playAndPauseShareATitle() {
        let shortcut = Shortcut(key: KeyChord("SPACE"), command: InputCommand("cycle", ["playback.paused"]), origin: .standard)
        #expect(Localization.resolve(shortcut.title, "en") == "Play or Pause")
    }
}
