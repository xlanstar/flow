@testable import FlowExternal
import FlowModuleABI
import FlowModuleAPI
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import Testing

/// `Installed Modules/` and `--module` bundles as `ExternalModule`s, and the record of a load in progress
/// (docs/architecture/modules.md#external-modules).
@MainActor
final class InstalledModulesTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "InstalledModules-\(UUID().uuidString)", directoryHint: .isDirectory)

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    /// A bundle with a manifest and a dylib that is never loaded: enough to list it.
    @discardableResult
    func writeBundle(at url: URL, id: String, name: String? = nil, version: String = "1.0.0", placement: Any? = nil) throws -> URL {
        try FileManager.default.createDirectory(at: url.appending(path: "Contents/MacOS"), withIntermediateDirectories: true)
        var manifest: [String: Any] = ["id": id, "name": name ?? id, "version": version, "abi": 0]
        manifest["placement"] = placement
        try JSONSerialization.data(withJSONObject: manifest).write(to: url.appending(path: "Contents/flowmodule.json"))
        try Data().write(to: url.appending(path: "Contents/MacOS/Module.dylib"))
        return url
    }

    /// `<id>/receipt.json` and, if `active`, the bundle `<id>/<active>/`.
    func install(_ id: String, active: String?, added: String? = nil, manifestID: String? = nil, placement: Any? = nil) throws {
        let module = directory.appending(path: id, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: module, withIntermediateDirectories: true)
        var receipt: [String: Any] = ["source": "file"]
        receipt["active"] = active
        receipt["added"] = added
        try JSONSerialization.data(withJSONObject: receipt).write(to: module.appending(path: "receipt.json"))
        if let active {
            try writeBundle(at: module.appending(path: active), id: manifestID ?? id, version: active, placement: placement)
        }
    }

    @Test func listsActiveVersionsInTheOrderAdded() throws {
        try install("com.example.later", active: "2.0.0", added: "2026-02-01T00:00:00Z")
        try install("com.example.earlier", active: "1.0.0", added: "2026-01-01T00:00:00Z", placement: ["before": "dev.lanstar.flow.dav1d"])
        try install("com.example.uninstalled", active: nil)
        try install("com.example.mismatched", active: "1.0.0", manifestID: "com.example.other")
        try writeBundle(at: directory.appending(path: ".staging/1"), id: "com.example.staged")

        let modules = InstalledModules(directory: directory).modules()
        #expect(modules.map(\.id) == ["com.example.earlier", "com.example.later"])
        #expect(modules.map(\.version) == ["1.0.0", "2.0.0"])
        #expect(modules.map(\.source) == ["file", "file"])
        #expect(modules.map(\.placement) == [.before("dev.lanstar.flow.dav1d"), .last])
    }

    @Test func developmentBundlesReplaceInstalledOnes() throws {
        try install("com.example.one", active: "1.0.0")
        try install("com.example.two", active: "1.0.0")
        let development = try writeBundle(
            at: directory.appending(path: "Development/One.flowmodule"),
            id: "com.example.one",
            name: "One (dev)",
            placement: "first"
        )
        let missing = directory.appending(path: "missing")

        let modules = InstalledModules(directory: directory).modules(development: [missing, development])
        #expect(modules.map(\.id) == ["com.example.two", "com.example.one"])
        #expect(modules.last?.name == "One (dev)")
        #expect(modules.last?.source == "development")
        #expect(modules.last?.placement == .first)
    }

    /// At launch, what installs left: `.staging/` and versions other than the active one. A folder without a receipt is
    /// not touched.
    @Test func removeLeftoversKeepsActiveVersions() throws {
        try install("com.example.upgraded", active: "2.0.0")
        try writeBundle(at: directory.appending(path: "com.example.upgraded/1.0.0"), id: "com.example.upgraded")
        try install("com.example.uninstalled", active: nil)
        try writeBundle(at: directory.appending(path: "com.example.uninstalled/1.0.0"), id: "com.example.uninstalled")
        try writeBundle(at: directory.appending(path: "com.example.unknown/1.0.0"), id: "com.example.unknown")
        try writeBundle(at: directory.appending(path: ".staging/unnamed"), id: "com.example.staged")

        InstalledModules(directory: directory).removeLeftovers()
        let remaining = try #require(FileManager.default.subpaths(atPath: directory.path)).filter { $0.split(separator: "/").count == 2 }
        #expect(Set(remaining) == [
            "com.example.upgraded/receipt.json", "com.example.upgraded/2.0.0",
            "com.example.uninstalled/receipt.json", "com.example.unknown/1.0.0",
        ])
    }

    /// `.staging/<pid>-<uuid>` of a process that ended goes; one of another Flow running now, mid-install, stays.
    @Test func removeLeftoversKeepsStagingOfRunningProcesses() throws {
        let ended = Process()
        ended.executableURL = URL(filePath: "/usr/bin/true")
        try ended.run()
        ended.waitUntilExit()
        // launchd: always running.
        for name in ["1-running", "\(ended.processIdentifier)-ended", "unnamed"] {
            try writeBundle(at: directory.appending(path: ".staging/\(name)"), id: "com.example.staged")
        }
        InstalledModules(directory: directory).removeLeftovers()
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.appending(path: ".staging").path) == ["1-running"])
    }

    @Test func missingDirectoryListsNothing() {
        #expect(InstalledModules(directory: directory).modules().isEmpty)
    }

    /// `ExternalModule.retire` retires the bundle's image: FlowModule.destroy runs once nothing uses it, and `make`
    /// makes a module that does not activate.
    @Test func retireDestroysTheModule() async throws {
        let fixture = try await TestModule()
        let external = try #require(InstalledModules(directory: directory).modules(development: [fixture.root]).first)
        let retire = try #require(external.retire)
        do {
            let module = external.make()
            try module.activate(RecordingComponentRegistrar().context)
            module.deactivate()
        }
        #expect(fixture.counter("module_destroy") == 0)
        retire()
        #expect(fixture.counter("module_destroy") == 1)
        #expect(throws: NativeModuleError.retired) { try external.make().activate(RecordingComponentRegistrar().context) }
        #expect(fixture.counter("used_after_destroy") == 0)
    }

    /// While the module's entry point and activate run, `.loading` holds its id; it goes after, also after a throw.
    @Test(arguments: [false, true])
    func loadingIsRecordedWhileTheModuleRuns(activateFails: Bool) async throws {
        let record = directory.appending(path: ".loading")
        let fixture = try await TestModule(defines: [#"TEST_LOADING_RECORD="\#(record.path)""#] + (activateFails ? ["TEST_ACTIVATE_FAILS"] : []))
        let module = try #require(InstalledModules(directory: directory).modules(development: [fixture.root]).first)
        let activate = { try module.make().activate(RecordingComponentRegistrar().context) }
        if activateFails {
            #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_FAILED, message: "activation failed on purpose")) { try activate() }
        } else {
            try activate()
        }
        #expect(fixture.counter("loading_recorded") == 2)
        #expect(!FileManager.default.fileExists(atPath: record.path))
    }

    @Test func interruptedLoadIsTakenOnce() throws {
        let installed = InstalledModules(directory: directory)
        #expect(installed.takeInterruptedLoad() == nil)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("com.example.crash".utf8).write(to: directory.appending(path: ".loading"))
        #expect(installed.takeInterruptedLoad() == "com.example.crash")
        #expect(installed.takeInterruptedLoad() == nil)

        try Data("../not an id".utf8).write(to: directory.appending(path: ".loading"))
        #expect(installed.takeInterruptedLoad() == nil)
    }

    /// The record names the process loading; this one's number was the crashed run's, reused.
    @Test func interruptedLoadOfThisProcessNumberIsTaken() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("com.example.crash\n\(getpid())".utf8).write(to: directory.appending(path: ".loading"))
        #expect(InstalledModules(directory: directory).takeInterruptedLoad() == "com.example.crash")
    }

    /// Another Flow running now is loading the module: not a crash, and its record stays.
    @Test func loadOfARunningProcessStays() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let record = directory.appending(path: ".loading")
        // launchd: always running, and owned by root, so kill(1, 0) fails with EPERM.
        try Data("com.example.busy\n1".utf8).write(to: record)
        #expect(InstalledModules(directory: directory).takeInterruptedLoad() == nil)
        #expect(FileManager.default.fileExists(atPath: record.path))
    }
}
