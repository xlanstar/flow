@_spi(Benchmark) @testable import FlowComposition
import FlowComponents
import FlowEngine
import FlowModuleHost
import FlowPlayerAPI
import FlowSettingsAPI
import FlowUserShaders
import Foundation
import Testing

/// settings.json's `render.user-shaders` and `render.user-shader-opts` move to `render.display-nodes` before the file is
/// read, once (docs/settings.md#settingsjson).
@MainActor
@Suite(.serialized)
final class UserShaderSettingsMigrationTests {
    let root = FileManager.default.temporaryDirectory.appending(path: "FlowUserShaderMigration-\(UUID().uuidString)", directoryHint: .isDirectory)
    var settings: URL { root.appending(path: "settings", directoryHint: .isDirectory) }
    var storage: URL { root.appending(path: "Modules", directoryHint: .isDirectory) }
    var shaders: URL { storage.appending(path: UserShadersModule.id, directoryHint: .isDirectory) }
    var fileURL: URL { settings.appending(path: "settings.json") }

    static let pass = "//!HOOK MAIN\n//!BIND HOOKED\nvec4 hook() { return HOOKED_tex(HOOKED_pos); }\n"

    init() throws {
        try FileManager.default.createDirectory(at: settings, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: shaders, withIntermediateDirectories: true)
        try shader("a.glsl", "//!PARAM strength\n//!TYPE float\n0.5\n//!PARAM mode\n//!TYPE ENUM int\nfast\nbest\n" + Self.pass)
        try shader("b.glsl", "//!PARAM strength\n//!TYPE float\n1.0\n" + Self.pass)
        try shader("broken.glsl", "no directives")
    }

    deinit {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appending(path: "settings").path)
        try? FileManager.default.removeItem(at: root)
    }

    func shader(_ name: String, _ text: String) throws {
        try Data(text.utf8).write(to: shaders.appending(path: name))
    }

    func migrate(_ text: String) throws -> String {
        try text.write(to: fileURL, atomically: true, encoding: .utf8)
        UserShaderSettingsMigration.migrate(settingsDirectory: settings, shaders: shaders)
        return try String(contentsOf: fileURL, encoding: .utf8)
    }

    @Test func eachNameBecomesAnEntryWithTheOptionsItsParamsTake() throws {
        let migrated = try migrate("""
        {
            // Mine.
            "audio.mute": true,
            "render.user-shaders": ["a.glsl", "b.glsl", "missing.glsl", "broken.glsl", "../x.glsl", "a.glsl"],
            "render.user-shader-opts": {"strength": 0.25, "mode": 1, "taps": 3}
        }

        """)
        #expect(migrated == """
        {
            // Mine.
            "audio.mute": true,
            "render.display-nodes": [
                {"type": "user-shader.a.glsl", "bypass": false, "strength": 0.25, "mode": "best"},
                {"type": "user-shader.b.glsl", "bypass": false, "strength": 0.25},
                {"type": "user-shader.missing.glsl", "bypass": false},
                {"type": "user-shader.broken.glsl", "bypass": false}
            ]
        }

        """)
        #expect(try migrate(migrated) == migrated, "Once")
    }

    @Test func aFileWithoutTheOldKeysIsLeftAsItIs() throws {
        let text = "{\n    // Mine.\n    \"render.display-nodes\": []\n}\n"
        #expect(try migrate(text) == text)
        try FileManager.default.removeItem(at: fileURL)
        UserShaderSettingsMigration.migrate(settingsDirectory: settings, shaders: shaders)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path), "No file, none made")
    }

    @Test func entriesGoAfterTheDisplayNodesThere() throws {
        let migrated = try migrate(#"{"render.display-nodes": [{"type": "x"}], "render.user-shaders": ["b.glsl"]}"#)
        #expect(migrated == "{\"render.display-nodes\": [\n    {\"type\": \"x\"},\n    {\"type\": \"user-shader.b.glsl\", \"bypass\": false}\n]}")
    }

    /// Only numbers, and an `ENUM`'s choice by name or index: what the old Property ran.
    @Test func optionsKeepOnlyWhatTheParamsTake() throws {
        let migrated = try migrate(#"{"render.user-shaders": ["a.glsl"], "render.user-shader-opts": {"strength": "high", "mode": 1.0}}"#)
        #expect(migrated.contains(#"{"type": "user-shader.a.glsl", "bypass": false, "mode": "best"}"#))
        let named = try migrate(#"{"render.user-shaders": ["a.glsl"], "render.user-shader-opts": {"strength": 2, "mode": "fast"}}"#)
        #expect(named.contains(#"{"type": "user-shader.a.glsl", "bypass": false, "strength": 2, "mode": "fast"}"#))
        let outside = try migrate(#"{"render.user-shaders": ["a.glsl"], "render.user-shader-opts": {"mode": 2}}"#)
        #expect(outside.contains(#"{"type": "user-shader.a.glsl", "bypass": false}"#))
        let optionsOnly = try migrate(#"{"render.user-shader-opts": {"mode": 1}}"#)
        #expect(optionsOnly == "{}", "No names: no entries")
    }

    /// Its node type takes no parameters, so none replaces the entry's `type` or `bypass`.
    @Test func aShaderWhoseParamsEntriesCannotHoldTakesNone() throws {
        try shader("named.glsl", "//!PARAM type\n//!TYPE float\n1.0\n//!PARAM bypass\n//!TYPE float\n1.0\n" + Self.pass)
        let migrated = try migrate(#"{"render.user-shaders": ["named.glsl"], "render.user-shader-opts": {"type": 2, "bypass": 1}}"#)
        #expect(migrated.contains(#"{"type": "user-shader.named.glsl", "bypass": false}"#))
    }

    /// A comment between the old key's value and its comma once crashed every launch.
    @Test(arguments: [
        #"{"render.user-shaders": ["b.glsl"] /* old */, "audio.mute": true}"#,
        "{\"render.user-shaders\": [\"b.glsl\"] // old\n, \"audio.mute\": true}",
    ])
    func aCommentBeforeTheCommaStays(text: String) throws {
        let migrated = try migrate(text)
        #expect(migrated.contains("old") && migrated.contains(#""audio.mute": true"#))
        #expect(migrated.contains(#"{"type": "user-shader.b.glsl", "bypass": false}"#))
        #expect(!migrated.contains(UserShaderSettingsMigration.shadersKey))
    }

    @Test func aFileItCannotEditIsLeftForTheNextLaunch() throws {
        let broken = #"{"render.user-shaders": ["a.glsl"],, }"#
        #expect(try migrate(broken) == broken)
        let notAList = #"{"render.display-nodes": 1, "render.user-shaders": ["a.glsl"]}"#
        #expect(try migrate(notAList) == notAList)
        let text = #"{"render.user-shaders": ["a.glsl"]}"#
        try text.write(to: fileURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: settings.path)
        UserShaderSettingsMigration.migrate(settingsDirectory: settings, shaders: shaders)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: settings.path)
        #expect(try String(contentsOf: fileURL, encoding: .utf8) == text, "Read-only")
    }

    @Test func aLinkedFileIsRewrittenWhereItPoints() throws {
        let target = root.appending(path: "dotfiles/settings.json")
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try #"{"render.user-shaders": ["b.glsl"]}"#.write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: fileURL, withDestinationURL: target)
        UserShaderSettingsMigration.migrate(settingsDirectory: settings, shaders: shaders)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: fileURL.path) == target.path)
        #expect(try String(contentsOf: target, encoding: .utf8).contains(#"{"type": "user-shader.b.glsl", "bypass": false}"#))
    }

    /// The player migrates before it reads the file: the first video plays with the entries.
    @Test func thePlayerStartsWithTheEntries() async throws {
        try #"{"render.user-shaders": ["b.glsl"]}"#.write(to: fileURL, atomically: true, encoding: .utf8)
        let player = try FlowPlayer(
            modules: [],
            external: [],
            safeMode: false,
            vocabulary: FrontendVocabulary(),
            configuration: EngineConfiguration(),
            required: [],
            settingsDirectory: settings,
            moduleStorageDirectory: storage
        )
        let entry: PropertyObject = ["type": .string("user-shader.b.glsl"), "bypass": .bool(false)]
        #expect(player.api.value(of: .renderDisplayNodes) == [entry])
        #expect(player.settings?.issues.isEmpty == true)
        await player.shutdown()
    }
}
