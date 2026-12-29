@_spi(Benchmark) @testable import FlowComposition
import FlowModuleAPI
import FlowPlayerAPI
import FlowSettingsAPI
import Foundation
import Testing

/// What `FlowPlayer.crashNotices` tells the app (docs/architecture/modules.md#recovery).
extension ModuleSettingsTests {
    /// What the app is told, collected once `shutdown()` ends the stream.
    func notices(_ player: FlowPlayer) async -> [CrashNotice] {
        await player.shutdown()
        var notices: [CrashNotice] = []
        for await notice in player.crashNotices {
            notices.append(notice)
        }
        return notices
    }

    @Test func interruptedLoadIsTold() async throws {
        let player = try player(
            settings: nil,
            external: [ExternalModule(id: "ext.crash", name: "Crash") { SourceModule() }],
            interruptedLoad: "ext.crash"
        )
        #expect(await notices(player) == [.moduleDisabled(id: "ext.crash", name: "Crash")])
    }

    /// Two launches in a row crashed soon after starting: safe mode is offered, unless in it already, without external
    /// modules, or after a module that crashed loading was disabled.
    @Test func repeatedLaunchCrashesOfferSafeMode() async throws {
        var player = try player(settings: nil, external: [external("ext.one")], launchCrashes: 2)
        #expect(await notices(player) == [.repeatedLaunchCrashes])
        player = try self.player(settings: nil, external: [external("ext.one")], launchCrashes: 1)
        #expect(await notices(player).isEmpty)
        player = try self.player(settings: nil, external: [external("ext.one")], launchCrashes: 2, safeMode: true)
        #expect(await notices(player).isEmpty)
        player = try self.player(settings: nil, launchCrashes: 2)
        #expect(await notices(player).isEmpty)
        player = try self.player(settings: nil, external: [external("ext.one")], interruptedLoad: "ext.one", launchCrashes: 2)
        #expect(await notices(player) == [.moduleDisabled(id: "ext.one", name: "ext.one")])
    }

    /// The launch `FlowModules.beginLaunch` recorded ends at shutdown, so quitting soon after starting is not a crash.
    @Test func shutdownEndsTheLaunch() async throws {
        try FileManager.default.createDirectory(at: installedDirectory, withIntermediateDirectories: true)
        #expect(FlowModules.beginLaunch(installedIn: installedDirectory) == 0)
        let launches = installedDirectory.appending(path: ".launches", directoryHint: .isDirectory)
        #expect(try FileManager.default.contentsOfDirectory(atPath: launches.path).count == 1)
        let player = try player(settings: nil, installedDirectory: installedDirectory)
        await player.shutdown()
        #expect(try FileManager.default.contentsOfDirectory(atPath: launches.path).isEmpty)
    }

    /// MetricKit's crashes in modules disabled already, e.g. for crashing while loading, are not told again.
    @Test func crashedModulesAreToldUnlessDisabled() async throws {
        let player = try player(settings: #"{ "modules.disabled": ["ext.off"] }"#)
        player.modulesCrashed([("ext.on", "On"), ("ext.off", "Off")])
        #expect(await notices(player) == [.moduleCrashed(id: "ext.on", name: "On")])
    }
}
