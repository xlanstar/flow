@testable import FlowExternal
import CryptoKit
import Darwin
import FlowModuleAPI
import FlowModuleFormat
import FlowPlayerAPI
import Foundation
import Testing

@MainActor
final class InstallRecord {
    /// What `isAdded` finds.
    var added: Set<String> = ["dev.lanstar.flow.dav1d"]
    var installed: [ExternalModule] = []
    var uninstalled: [String] = []
}

/// Installing `.flowmodule` files into `Installed Modules/` (docs/architecture/modules.md#installation).
@MainActor
final class ExternalModuleInstallerTests {
    let root = FileManager.default.temporaryDirectory.appending(path: "ModuleInstaller-\(UUID().uuidString)", directoryHint: .isDirectory)
    let record = InstallRecord()
    let installer: ExternalModuleInstaller
    var directory: URL { root.appending(path: "Installed Modules", directoryHint: .isDirectory) }
    var storage: URL { root.appending(path: "Modules", directoryHint: .isDirectory) }
    let id = "com.example.synthetic"
    /// Community Modules, apart from other tests' routes; unrouted unless a test routes it.
    let catalogURL = URL(string: "https://flow.test/")!.appending(path: "\(UUID().uuidString)/modules.json")
    var catalogCache: URL { root.appending(path: "Caches/community-modules") }

    init() {
        let record = record
        installer = ExternalModuleInstaller(
            installed: InstalledModules(directory: root.appending(path: "Installed Modules", directoryHint: .isDirectory)),
            storage: root.appending(path: "Modules", directoryHint: .isDirectory),
            isAdded: { record.added.contains($0) },
            didInstall: { record.installed.append($0) },
            didUninstall: { record.uninstalled.append($0) },
            session: GitHubStub.session,
            catalog: CommunityCatalog(url: catalogURL, cacheFile: root.appending(path: "Caches/community-modules"))
        )
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    /// SyntheticModule.c zipped as `flow-module pack` does, with `fields` over its manifest.
    func moduleFile(version: String = "1.0.0", _ fields: [String: any Sendable] = [:]) async throws -> URL {
        let manifest = TestModule.manifest.merging(fields) { $1 }.merging(["version": version]) { $1 }
        let fixture = try await TestModule(manifest: manifest, validated: false)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appending(path: "\(UUID().uuidString).flowmodule")
        try await TestModule.run("ditto", ["-c", "-k", "--norsrc", "--noextattr", "--noqtn", "--noacl", fixture.root.path, file.path])
        return file
    }

    func sha256(of file: URL) throws -> String {
        try SHA256.hash(data: Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined()
    }

    /// Records the module `id` as installed from `source`, or uninstalled without an `active` version.
    func writeReceipt(of id: String, active: String?, source: String) throws {
        let folder = directory.appending(path: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try ModuleReceipt(active: active.flatMap(SemanticVersion.init), source: source).write(to: folder.appending(path: "receipt.json"))
    }

    func receipt() throws -> ModuleReceipt {
        try ModuleReceipt(contentsOf: directory.appending(path: "\(id)/receipt.json"))
    }

    func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: directory.appending(path: path).path)
    }

    var staged: [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.appending(path: ".staging").path)) ?? []
    }

    @Test func installsAFile() async throws {
        let file = try await moduleFile(["requires": ["media.source"], "provides": ["schemes": ["synthetic"]], "placement": "first"])
        let prepared = try await installer.prepare(file)
        #expect([prepared.id, prepared.name, prepared.version, prepared.source] == [id, "Synthetic", "1.0.0", "file"])
        #expect(prepared.requires == ["media.source"])
        #expect([prepared.codecs, prepared.schemes, prepared.runtimes] == [[], ["synthetic"], []])
        #expect(prepared.placement == .first)
        #expect(prepared.change == .install)
        #expect(!prepared.hasOtherSourceData)
        #expect(staged == ["\(getpid())-\(prepared.preparation.uuidString).bundle"])
        #expect(record.installed.isEmpty)
        // As if the download's mark had carried over to the extracted files.
        let stagedBinary = directory.appending(path: ".staging/\(staged[0])/Contents/MacOS/Module.dylib").path
        let quarantine = Array("0081;00000000;Test;".utf8)
        #expect(setxattr(stagedBinary, "com.apple.quarantine", quarantine, quarantine.count, 0, XATTR_NOFOLLOW) == 0)

        try installer.install(prepared.preparation)
        let binary = directory.appending(path: "\(id)/1.0.0/Contents/MacOS/Module.dylib").path
        #expect(getxattr(binary, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) == -1)
        let receipt = try receipt()
        #expect(receipt.active?.description == "1.0.0")
        #expect(receipt.source == "file")
        #expect(try receipt.sha256 == sha256(of: file))
        #expect(receipt.added != nil)
        #expect(staged.isEmpty)
        #expect(record.installed.map(\.id) == [id])
        #expect(record.installed.map(\.version) == ["1.0.0"])
        #expect(record.installed.map(\.source) == ["file"])
        #expect(record.installed.map(\.placement) == [.first])
        #expect(InstalledModules(directory: directory).modules().map(\.id) == [id])
        #expect(throws: ExternalModuleInstaller.Failure.notPrepared) { try installer.install(prepared.preparation) }
    }

    /// A newer version goes beside the one installed, which the next launch removes; the order added stays.
    @Test func upgradesAndDowngrades() async throws {
        try await installer.install(installer.prepare(moduleFile(version: "1.0.0")).preparation)
        let added = try receipt().added

        let upgrade = try await installer.prepare(moduleFile(version: "1.1.0"))
        #expect(upgrade.change == .upgrade(from: "1.0.0"))
        try installer.install(upgrade.preparation)
        #expect(try receipt().active?.description == "1.1.0")
        #expect(try receipt().added == added)
        #expect(exists("\(id)/1.0.0") && exists("\(id)/1.1.0"))
        #expect(record.installed.map(\.version) == ["1.0.0", "1.1.0"])

        let downgrade = try await installer.prepare(moduleFile(version: "1.0.1"))
        #expect(downgrade.change == .downgrade(from: "1.1.0"))
        installer.cancel(downgrade.preparation)

        // The one in place may be loaded: it moves to `.staging/`, which a launch after this run removes.
        let reinstall = try await installer.prepare(moduleFile(version: "1.1.0"))
        #expect(reinstall.change == .reinstall)
        try installer.install(reinstall.preparation)
        #expect(exists("\(id)/1.1.0/Contents/flowmodule.json"))
        #expect(staged.count == 1)

        InstalledModules(directory: directory).removeLeftovers()
        #expect(!exists("\(id)/1.0.0"))
        #expect(exists("\(id)/1.1.0/Contents/flowmodule.json"))
        #expect(staged.isEmpty)
        #expect(InstalledModules(directory: directory).modules().map(\.version) == ["1.1.0"])
    }

    /// Rejected before the user confirms, the extracted files removed.
    @Test func rejectsWhatFlowWouldNotLoad() async throws {
        let notZip = root.appending(path: "a.flowmodule")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("not a zip".utf8).write(to: notZip)
        let cases: [(file: URL, reason: String)] = try await [
            (notZip, "invalid archive: not a zip archive whose entries cover every byte"),
            (moduleFile(["abi": 1]), "ABI 1 is not supported"),
            (moduleFile(["requires": ["x-missing"]]), "missing capabilities: x-missing"),
            // Never added: at every launch too.
            (moduleFile(["placement": ["after": "com.example.missing"]]), "placement names com.example.missing, which is not added"),
        ]
        for (file, reason) in cases {
            await #expect(throws: ExternalModuleInstaller.Failure.invalidModule(reason)) { try await installer.prepare(file) }
        }
        #expect(staged.isEmpty)
        #expect(!exists(id))
    }

    /// Hashed while extracting: a file that does not read fails as before either is done, and nothing stays.
    @Test func missingFileFails() async {
        let missing = root.appending(path: "missing.flowmodule")
        await #expect {
            try await installer.prepare(missing)
        } throws: { error in
            if case ExternalModuleInstaller.Failure.failed = error { true } else { false }
        }
        #expect(staged.isEmpty)
    }

    @Test func cancelRemovesTheExtractedFiles() async throws {
        let prepared = try await installer.prepare(moduleFile())
        installer.cancel(prepared.preparation)
        #expect(staged.isEmpty)
        #expect(throws: ExternalModuleInstaller.Failure.notPrepared) { try installer.install(prepared.preparation) }
        #expect(!exists(id))
        #expect(record.installed.isEmpty)
    }

    @Test func placementNextToAnAddedModuleIsAccepted() async throws {
        let prepared = try await installer.prepare(moduleFile(["placement": ["before": "dev.lanstar.flow.dav1d"]]))
        #expect(prepared.placement == .before("dev.lanstar.flow.dav1d"))
    }

    /// Reinstalling a version whose new files fail to move keeps the one installed in place.
    @Test func failedReinstallKeepsTheInstalledVersion() async throws {
        try await installer.install(installer.prepare(moduleFile()).preparation)
        let reinstall = try await installer.prepare(moduleFile())
        try FileManager.default.removeItem(at: directory.appending(path: ".staging/\(staged[0])"))
        expectFailed { try installer.install(reinstall.preparation) }
        #expect(exists("\(id)/1.0.0/Contents/flowmodule.json"))
        #expect(staged.isEmpty)
        #expect(InstalledModules(directory: directory).modules().map(\.id) == [id])
    }

    /// Without a receipt naming it, nothing would list or remove the version moved into place.
    @Test func failedReceiptRemovesTheNewVersion() async throws {
        try FileManager.default.createDirectory(at: directory.appending(path: "\(id)/receipt.json"), withIntermediateDirectories: true)
        let prepared = try await installer.prepare(moduleFile())
        expectFailed { try installer.install(prepared.preparation) }
        #expect(!exists("\(id)/1.0.0"))
        #expect(staged.isEmpty)
        #expect(record.installed.isEmpty)
    }

    /// Expects `.failed`, whose detail is the system's.
    func expectFailed(_ body: () throws -> Void, sourceLocation: SourceLocation = #_sourceLocation) {
        let error = #expect(throws: ExternalModuleInstaller.Failure.self, sourceLocation: sourceLocation) { try body() }
        if case .failed = error {} else { Issue.record("\(String(describing: error))", sourceLocation: sourceLocation) }
    }

    /// The receipt keeps only the source, so installing again from it does not warn about the data left.
    @Test func uninstallKeepsTheSource() async throws {
        try await installer.install(installer.prepare(moduleFile()).preparation)
        try installer.uninstall(id)
        #expect(record.uninstalled == [id])
        #expect(!exists("\(id)/1.0.0"))
        let receipt = try receipt()
        #expect(receipt.active == nil && receipt.sha256 == nil && receipt.added == nil)
        #expect(receipt.source == "file")
        #expect(InstalledModules(directory: directory).modules().isEmpty)
        #expect(throws: ExternalModuleInstaller.Failure.notInstalled(id)) { try installer.uninstall(id) }
        #expect(throws: ExternalModuleInstaller.Failure.notInstalled("..")) { try installer.uninstall("..") }

        try FileManager.default.createDirectory(at: storage.appending(path: id), withIntermediateDirectories: true)
        try Data().write(to: storage.appending(path: "\(id)/data"))
        let again = try await installer.prepare(moduleFile())
        #expect(again.change == .install)
        #expect(!again.hasOtherSourceData)
    }

    /// Data a module of the id left, from another source or one unknown, is flagged.
    @Test(arguments: [(nil, true), ("file", false), ("github:example/synthetic", true)] as [(String?, Bool)])
    func flagsDataOfAnotherSource(recorded: String?, flagged: Bool) async throws {
        try FileManager.default.createDirectory(at: storage.appending(path: id), withIntermediateDirectories: true)
        try Data().write(to: storage.appending(path: "\(id)/data"))
        if let recorded { try writeReceipt(of: id, active: nil, source: recorded) }
        #expect(try await installer.prepare(moduleFile()).hasOtherSourceData == flagged)
    }

    /// `Modules/<id>/` once a module made it; none for an id that is not one.
    @Test func dataFolderExistsOnceMade() throws {
        #expect(installer.dataFolder(of: id) == nil)
        try FileManager.default.createDirectory(at: storage.appending(path: id), withIntermediateDirectories: true)
        #expect(installer.dataFolder(of: id) == storage.appending(path: id, directoryHint: .isDirectory))
        #expect(installer.dataFolder(of: "..") == nil)
    }
}
