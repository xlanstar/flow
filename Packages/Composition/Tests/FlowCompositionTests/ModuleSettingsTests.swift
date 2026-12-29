@_spi(Benchmark) @testable import FlowComposition
import FlowComponents
import FlowEngine
import FlowModuleAPI
import FlowModuleHost
import FlowPlayerAPI
import FlowSettingsAPI
import FlowTestSupport
import Foundation
import Testing

/// Provides the demuxer, the one required kind in these tests.
private final class DemuxModule: FlowModule {
    static let id = "test.demux"
    static let name = "Demux"
    init() {}
    func activate(_ context: ModuleContext) throws {
        try context.components.register(MockDemuxerFactory(media: MockMedia()))
    }

    func deactivate() {}
}

final class SourceModule: FlowModule {
    static let id = "test.source"
    static let name = "Source"
    init() {}
    func activate(_ context: ModuleContext) throws {
        try context.components.register(MockSourceFactory())
    }

    func deactivate() {}
}

/// Registers a savable property, as a module with a settings panel does.
private final class LevelModule: FlowModule {
    static let id = "test.level"
    static let name = "Level"
    static let level = PropertyKey<Int>("level.value")
    init() {}
    func activate(_ context: ModuleContext) throws {
        try context.vocabulary.register(PropertyDescriptor(Self.level, default: 1, savable: true, summary: "Level."))
    }

    func deactivate() {}
}

@MainActor
final class Made {
    var total = 0
}

/// `modules.disabled` from the settings files and `PlayerAPI` (docs/architecture/modules.md#enabling-and-disabling): read before the
/// modules start, applied as it changes, and shown in `modules.list`.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
final class ModuleSettingsTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "FlowModuleSettings-\(UUID().uuidString)", directoryHint: .isDirectory)
    let made = Made()

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    func player(
        settings: String?,
        modules extra: [ModuleEntry] = [],
        external: [ExternalModule] = [],
        interruptedLoad: String? = nil,
        launchCrashes: Int = 0,
        safeMode: Bool = false,
        installedDirectory: URL? = nil
    ) throws -> FlowPlayer {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let settings { try write(settings) }
        let made = made
        return try FlowPlayer(
            modules: [
                ModuleEntry(DemuxModule.self),
                ModuleEntry(id: SourceModule.id, name: SourceModule.name) {
                    made.total += 1
                    return SourceModule()
                },
            ] + extra,
            external: external,
            interruptedLoad: interruptedLoad,
            launchCrashes: launchCrashes,
            safeMode: safeMode,
            vocabulary: FrontendVocabulary(),
            configuration: EngineConfiguration(),
            required: [.demuxer],
            settingsDirectory: directory,
            installedDirectory: installedDirectory
        )
    }

    func write(_ text: String) throws {
        try text.write(to: directory.appending(path: "settings.json"), atomically: true, encoding: .utf8)
    }

    func modules(_ player: FlowPlayer) -> [String: PlayerModule] {
        Dictionary(uniqueKeysWithValues: player.api.value(of: .modulesList).map { ($0.id, $0) })
    }

    /// Polls for the settings file watcher; fails after 3 s.
    func eventually(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<300 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition(), sourceLocation: sourceLocation)
    }

    @Test func disabledInSettingsIsNeverMade() async throws {
        let player = try player(settings: #"{ "modules.disabled": ["test.source"] }"#)
        #expect(made.total == 0)
        let list = player.api.value(of: .modulesList)
        #expect(list.map(\.id) == [DemuxModule.id, SourceModule.id])
        #expect(list.map(\.isActive) == [true, false])
        #expect(list.map(\.isDisabled) == [false, true])
        #expect(list.map(\.name) == ["Demux", "Source"])
        #expect(player.settings?.issues.isEmpty == true)
        await player.shutdown()
    }

    /// Edits to settings.json apply while running; the only provider of a required kind stays active and says why.
    @Test func settingsChangesApplyLive() async throws {
        let player = try player(settings: nil)
        #expect(modules(player)[SourceModule.id]?.isActive == true)

        try write(#"{ "modules.disabled": ["test.source", "test.demux"] }"#)
        try await eventually { modules(player)[SourceModule.id]?.isActive == false }
        let demux = try #require(modules(player)[DemuxModule.id])
        #expect(demux.isActive && demux.isDisabled)
        #expect(demux.onlyProviderOf == ["demuxer"])

        try write("{}")
        try await eventually { modules(player)[SourceModule.id]?.isActive == true }
        #expect(modules(player)[DemuxModule.id]?.isDisabled == false)
        await player.shutdown()
    }

    /// A wrong value disables nothing.
    @Test(arguments: [#"{ "modules.disabled": "test.source" }"#, #"{ "modules.disabled": ["test.source", 1] }"#])
    func invalidDisabledListIsIgnored(settings: String) async throws {
        let player = try player(settings: settings)
        #expect(player.settings?.issues == [.invalidValue("modules.disabled")])
        // swiftformat:disable:next preferKeyPath - #expect treats the key path call as throwing.
        #expect(player.api.value(of: .modulesList).allSatisfy { $0.isActive })
        await player.shutdown()
    }

    /// One edit that starts or stops a module and sets its property: the issues and values match the properties
    /// registered after the edit.
    @Test func settingsOfAModuleTheSameEditStartsOrStops() async throws {
        let player = try player(settings: #"{ "modules.disabled": ["test.level"], "level.value": 3 }"#, modules: [ModuleEntry(LevelModule.self)])
        let settings = try #require(player.settings)
        #expect(settings.issues == [.unknownSetting("level.value")])

        try write(#"{ "level.value": 4 }"#)
        try await eventually { modules(player)[LevelModule.id]?.isActive == true }
        #expect(settings.issues.isEmpty)
        #expect(settings.value(ofSetting: "level.value") == .int(4))
        #expect(player.api.value(of: LevelModule.level) == 4)

        try write(#"{ "modules.disabled": ["test.level"], "level.value": 5 }"#)
        try await eventually { modules(player)[LevelModule.id]?.isActive == false }
        #expect(settings.issues == [.unknownSetting("level.value")])
        #expect(settings.value(ofSetting: "level.value") == nil)
        await player.shutdown()
    }

    @Test func setThroughPlayerAPI() async throws {
        let player = try player(settings: nil)
        try player.api.set(.modulesDisabled, to: [SourceModule.id])
        #expect(modules(player)[SourceModule.id]?.isActive == false)
        #expect(player.api.properties.contains { $0.name == "modules.disabled" && $0.isSavable })
        try player.api.set(.modulesDisabled, to: [])
        #expect(modules(player)[SourceModule.id]?.isActive == true)
        await player.shutdown()
    }

    /// A module's savable property takes a per-file override, which wins over its runtime value.
    @Test func fileOverridesReachModuleProperties() async throws {
        let player = try player(settings: nil, modules: [ModuleEntry(LevelModule.self)])
        try player.api.set(LevelModule.level, to: 3)
        #expect(player.replaceFileOverrides(["level.value": .int(5), "playback.state": .string("idle")]) == [.readOnly("playback.state")])
        #expect(player.api.value(of: LevelModule.level) == 5)
        await player.shutdown()
    }

    // MARK: External modules

    func external(_ id: String, _ placement: ModulePlacement = .last) -> ExternalModule {
        let made = made
        return ExternalModule(id: id, name: id, placement: placement) {
            made.total += 1
            return SourceModule()
        }
    }

    /// External modules go after the built-in ones unless placed elsewhere; one with a first-party id is left out.
    @Test func externalModulesFollowTheirPlacement() async throws {
        let player = try player(settings: nil, external: [
            external("ext.last"),
            external("ext.early", .before(SourceModule.id)),
            external("dev.lanstar.flow.fake"),
        ])
        #expect(player.api.value(of: .modulesList).map(\.id) == [DemuxModule.id, "ext.early", SourceModule.id, "ext.last"])
        #expect(player.api.value(of: .modulesList).map(\.isActive) == [true, true, true, true])
        #expect(player.api.value(of: .modulesList).map(\.placement) == [nil, .before(SourceModule.id), nil, .last])
        await player.shutdown()
    }

    /// A disabled built-in module kept at launch as the only provider goes once an external module provides the kind.
    @Test func externalModuleReplacesADisabledBuiltIn() async throws {
        let player = try player(
            settings: #"{ "modules.disabled": ["test.demux"] }"#,
            external: [ExternalModule(id: "ext.demux", name: "Demux") { DemuxModule() }]
        )
        let list = modules(player)
        #expect(list[DemuxModule.id].map { !$0.isActive && $0.isDisabled } == true)
        #expect(list["ext.demux"].map { $0.isActive && $0.onlyProviderOf == ["demuxer"] } == true)
        await player.shutdown()
    }

    /// An external demuxer placed first crashed Flow while loading, and the built-in one was disabled for it: the
    /// built-in one comes back for the missing kind, and the crashed module is not loaded again.
    @Test func crashedExternalModuleIsNotTheLaunchFallback() async throws {
        let crashed = Made()
        let player = try player(
            settings: #"{ "modules.disabled": ["test.demux"] }"#,
            external: [
                ExternalModule(id: "ext.demux", name: "Demux", placement: .first) {
                    crashed.total += 1
                    return DemuxModule()
                },
            ],
            interruptedLoad: "ext.demux"
        )
        let list = modules(player)
        #expect(crashed.total == 0)
        #expect(list["ext.demux"].map { !$0.isActive && $0.isDisabled } == true)
        #expect(list[DemuxModule.id].map { $0.isActive && $0.isDisabled && $0.onlyProviderOf == ["demuxer"] } == true)
        await player.shutdown()
    }

    /// Safe mode makes no external module and keeps `modules.disabled`.
    @Test func safeModeAddsNoExternalModule() async throws {
        let player = try player(settings: #"{ "modules.disabled": ["ext.one"] }"#, external: [external("ext.one"), external("ext.two")], safeMode: true)
        #expect(made.total == 1, "Only the built-in SourceModule")
        #expect(player.api.value(of: .modulesList).map(\.id) == [DemuxModule.id, SourceModule.id])
        #expect(player.api.value(of: .modulesDisabled) == ["ext.one"])
        await player.shutdown()
    }

    /// A module that crashed Flow while loading is disabled before the modules start, and saved so it stays off.
    @Test func interruptedLoadIsDisabledAndSaved() async throws {
        let player = try player(
            settings: #"{ "modules.disabled": ["test.source"] }"#,
            external: [external("ext.crash")],
            interruptedLoad: "ext.crash"
        )
        #expect(made.total == 0)
        #expect(player.api.value(of: .modulesDisabled) == ["test.source", "ext.crash"])
        #expect(modules(player)["ext.crash"].map { !$0.isActive && $0.isDisabled } == true)
        #expect(player.settings?.value(ofSetting: "modules.disabled") == ["test.source", "ext.crash"].propertyValue)
        await player.shutdown()
    }

    /// Installed modules and `--module` bundles, listed from their manifests and placed by them; these do not load.
    @Test func installedAndDevelopmentModulesFollowTheirManifests() async throws {
        let installed = directory.appending(path: "Installed Modules", directoryHint: .isDirectory)
        try writeBundle(at: installed.appending(path: "com.example.early/1.0.0"), id: "com.example.early", placement: ["before": SourceModule.id])
        try #"{"active": "1.0.0"}"#.write(to: installed.appending(path: "com.example.early/receipt.json"), atomically: true, encoding: .utf8)
        try writeBundle(at: directory.appending(path: "Dev.flowmodule"), id: "com.example.dev")
        let arguments = ["Flow", "--module", directory.appending(path: "Dev.flowmodule").path, "--safe-mode"]
        #expect(FlowModules.developmentModules(in: arguments) == [directory.appending(path: "Dev.flowmodule", directoryHint: .isDirectory)])

        let player = try player(settings: nil, external: FlowModules.external(arguments: arguments, installedIn: installed))
        let list = player.api.value(of: .modulesList)
        #expect(list.map(\.id) == [DemuxModule.id, "com.example.early", SourceModule.id, "com.example.dev"])
        #expect(list.filter { $0.id.hasPrefix("com.example.") }.allSatisfy { !$0.isActive && $0.failure != nil }, "An empty dylib")
        await player.shutdown()
    }

    /// A bundle with a manifest and an empty dylib.
    func writeBundle(at url: URL, id: String, placement: [String: String]? = nil) throws {
        try FileManager.default.createDirectory(at: url.appending(path: "Contents/MacOS"), withIntermediateDirectories: true)
        var manifest: [String: Any] = ["id": id, "name": id, "version": "1.0.0", "abi": 0]
        manifest["placement"] = placement
        try JSONSerialization.data(withJSONObject: manifest).write(to: url.appending(path: "Contents/flowmodule.json"))
        try Data().write(to: url.appending(path: "Contents/MacOS/Module.dylib"))
    }

    /// Installed while running: added in place and started unless disabled; uninstalled: off until the next launch, and
    /// its source told once.
    @Test func addAndRetireWhileRunning() async throws {
        let player = try player(settings: #"{ "modules.disabled": ["ext.off"] }"#)
        let retired = Made()
        try player.add(ExternalModule(id: "ext.on", name: "ext.on", placement: .first, make: { SourceModule() }, retire: { retired.total += 1 }))
        try player.add(external("ext.off"))
        #expect(throws: ModuleHostError.duplicateModule("ext.on")) { try player.add(external("ext.on")) }
        #expect(throws: ModuleHostError.reservedID("dev.lanstar.flow.x")) { try player.add(external("dev.lanstar.flow.x")) }
        var list = modules(player)
        #expect(player.api.value(of: .modulesList).first?.id == "ext.on")
        #expect(list["ext.on"]?.isActive == true)
        #expect(list["ext.off"]?.isActive == false)

        #expect(retired.total == 0)
        try player.retire("ext.on")
        list = modules(player)
        #expect(list["ext.on"]?.isActive == false)
        #expect(list["ext.on"]?.needsRestart == true)
        #expect(retired.total == 1)
        await player.shutdown()
        #expect(retired.total == 1)
    }

    /// A `.flowmodule` of `version` whose binary only exports the entry point, so it fails to activate.
    func moduleFile(version: String) throws -> URL {
        let bundle = directory.appending(path: "build-\(version)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bundle.appending(path: "Contents/MacOS"), withIntermediateDirectories: true)
        let manifest = ["id": "com.example.installed", "name": "Installed", "version": version, "abi": 0] as [String: Any]
        try JSONSerialization.data(withJSONObject: manifest).write(to: bundle.appending(path: "Contents/flowmodule.json"))
        let source = directory.appending(path: "module.c")
        try #"__attribute__((visibility("default"))) int flow_module_v0(const void *h, void *m, void *e) { return 0; }"#
            .write(to: source, atomically: true, encoding: .utf8)
        // The linker signs it ad hoc.
        try run("/usr/bin/xcrun", [
            "clang", "-dynamiclib", "-arch", "arm64", "-mmacosx-version-min=26.0", "-install_name", "@rpath/Module.dylib",
            "-o", bundle.appending(path: "Contents/MacOS/Module.dylib").path, source.path,
        ])
        let file = directory.appending(path: "installed-\(version).flowmodule")
        try run("/usr/bin/ditto", ["-c", "-k", "--norsrc", "--noextattr", "--noqtn", "--noacl", bundle.path, file.path])
        return file
    }

    func run(_ executable: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "\(executable) \(arguments.first ?? "")")
    }

    var installedDirectory: URL {
        directory.appending(path: "Installed Modules", directoryHint: .isDirectory)
    }

    /// Installed through `moduleInstaller`: listed with its version and source at once; a newer version replaces it, and
    /// uninstalling removes it, at the next launch.
    @Test func installedModuleIsListedAndItsUpgradeNeedsRestart() async throws {
        let player = try player(settings: nil, installedDirectory: installedDirectory)
        let installer = try #require(player.moduleInstaller)
        let prepared = try await installer.prepare(moduleFile(version: "1.0.0")) { _ in }
        #expect(prepared == PreparedModule(
            preparation: prepared.preparation, id: "com.example.installed", name: "Installed", version: "1.0.0", source: "file"
        ))
        try installer.install(prepared)
        var module = try #require(modules(player)["com.example.installed"])
        #expect(module.version == "1.0.0")
        #expect(module.source == "file")
        #expect(!module.needsRestart)

        let upgrade = try await installer.prepare(moduleFile(version: "1.1.0")) { _ in }
        #expect(upgrade.change == .upgrade(from: "1.0.0"))
        try installer.install(upgrade)
        module = try #require(modules(player)["com.example.installed"])
        #expect(module.version == "1.0.0", "The loaded version")
        #expect(module.needsRestart)
        #expect(throws: ModuleInstallError.notPrepared) { try installer.install(upgrade) }
        #expect(try await installer.checkForUpdates().isEmpty, "Not from GitHub: no request")
        await #expect(throws: ModuleInstallError.unsupportedURL) {
            try await installer.prepare(#require(URL(string: "https://example.com/installed.flowmodule"))) { _ in }
        }

        try installer.uninstall("com.example.installed")
        #expect(modules(player)["com.example.installed"]?.needsRestart == true)
        #expect(!FileManager.default.fileExists(atPath: installedDirectory.appending(path: "com.example.installed/1.1.0").path))
        await player.shutdown()
    }

    /// Safe mode loads no third-party code: a module installed then starts at the next launch.
    @Test func moduleInstalledInSafeModeStartsAtTheNextLaunch() async throws {
        let safe = try player(settings: nil, safeMode: true, installedDirectory: installedDirectory)
        let installer = try #require(safe.moduleInstaller)
        try await installer.install(installer.prepare(moduleFile(version: "1.0.0")) { _ in })
        #expect(modules(safe)["com.example.installed"] == nil)
        await safe.shutdown()

        let next = try player(settings: nil, external: FlowModules.external(arguments: [], installedIn: installedDirectory))
        #expect(modules(next)["com.example.installed"]?.version == "1.0.0")
        await next.shutdown()
    }
}
