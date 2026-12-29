@testable import FlowExternal
import Darwin
import FlowModuleFormat
import Foundation
import Testing

/// Launches that crashed soon after starting, and the modules on top of a crashed thread
/// (docs/architecture/modules.md#recovery).
@MainActor
final class CrashRecoveryTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "CrashRecovery-\(UUID().uuidString)", directoryHint: .isDirectory)

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    var launches: URL {
        directory.appending(path: ".launches", directoryHint: .isDirectory)
    }

    func writeLaunch(pid: pid_t, crashesBefore: Int) throws {
        try FileManager.default.createDirectory(at: launches, withIntermediateDirectories: true)
        try Data(String(crashesBefore).utf8).write(to: launches.appending(path: String(pid)))
    }

    @Test func noLaunchIsRecordedWithoutInstalledModules() {
        #expect(InstalledModules(directory: directory).beginLaunch() == 0)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    /// A record this process's number left was a run that crashed: the number was reused.
    @Test func launchesThatDidNotEndCountInARow() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let installed = InstalledModules(directory: directory)
        #expect(installed.beginLaunch() == 0)
        #expect(installed.beginLaunch() == 1)
        #expect(installed.beginLaunch() == 2)
        installed.endLaunch()
        #expect(try FileManager.default.contentsOfDirectory(atPath: launches.path).isEmpty)
        #expect(installed.beginLaunch() == 0)
    }

    /// Another Flow running now is not counted, and its record stays; one of an ended run counts and goes.
    @Test func runningLaunchIsNotACrash() throws {
        // launchd: always running.
        try writeLaunch(pid: 1, crashesBefore: 5)
        // Above macOS's largest pid, 99998: never running.
        try writeLaunch(pid: 99_999, crashesBefore: 1)
        #expect(InstalledModules(directory: directory).beginLaunch() == 2)
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: launches.path)) == ["1", String(getpid())])
    }

    /// Three threads; the second crashed, its top frame in `top`, then `frames` more in `image` named `imageName`, then
    /// the module.
    func callStackTree(top: UUID, image: UUID, imageName: String = "libsystem_c.dylib", frames: Int, module: UUID) -> Data {
        func frame(_ uuid: UUID, name: String = "image", caller: String?) -> String {
            #"{"binaryUUID": "\#(uuid.uuidString)", "binaryName": "\#(name)", "address": 4096, "offsetIntoBinaryTextSegment": 16, "sampleCount": 1\#(caller.map { #", "subFrames": [\#($0)]"# } ?? "")}"#
        }
        var crashed = frame(module, caller: frame(UUID(), caller: nil))
        for _ in 0..<frames {
            crashed = frame(image, name: imageName, caller: crashed)
        }
        crashed = frame(top, caller: crashed)
        let other = frame(module, caller: nil)
        return Data(#"""
        {"callStackPerThread": true, "callStacks": [
            {"threadAttributed": false, "callStackRootFrames": [\#(other)]},
            {"threadAttributed": true, "callStackRootFrames": [\#(crashed)]},
            {"callStackRootFrames": [\#(other)]}
        ]}
        """#.utf8)
    }

    @Test func topImagesAreTheCrashedThreadsFromTheTop() {
        let top = UUID()
        let image = UUID()
        let module = UUID()
        let tree = callStackTree(top: top, image: image, frames: 2, module: module)
        #expect(CrashedThread.topImages(in: tree, above: "Flow").prefix(4) == [top, image, image, module])
        let deep = callStackTree(top: top, image: image, frames: 20, module: module)
        #expect(CrashedThread.topImages(in: deep, above: "Flow").count == CrashedThread.topFrames)
        #expect(CrashedThread.topImages(in: Data("[]".utf8), above: "Flow").isEmpty)
    }

    /// Flow crashed in its own code, e.g. a sink a module's decoder called: the module below is not the cause.
    @Test func topImagesStopAtFlow() {
        let top = UUID()
        let tree = callStackTree(top: top, image: UUID(), imageName: "Flow", frames: 1, module: UUID())
        #expect(CrashedThread.topImages(in: tree, above: "Flow") == [top])
        #expect(CrashedThread.topImages(in: tree, above: nil).count == 4)
    }

    /// The image this code is in: here the test bundle, in Flow its executable.
    @Test func flowImageIsThisCodesImage() {
        #expect(CrashedThread.flowImage == Bundle(for: CrashRecoveryTests.self).executableURL?.lastPathComponent)
    }

    @Test func crashedModuleIsTheInstalledImageNearTheTop() async throws {
        let fixture = try await TestModule()
        let module = directory.appending(path: "com.example.synthetic", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: module, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixture.root, to: module.appending(path: "1.0.0"))
        try Data(#"{"active": "1.0.0", "source": "file"}"#.utf8).write(to: module.appending(path: "receipt.json"))
        let uuid = try #require(fixture.bundle.imageUUIDs().first)

        let installed = InstalledModules(directory: directory)
        let near = callStackTree(top: UUID(), image: UUID(), frames: CrashedThread.topFrames - 2, module: uuid)
        let far = callStackTree(top: UUID(), image: UUID(), frames: CrashedThread.topFrames, module: uuid)
        let crashed = installed.crashedModules([far, near, near], executable: "Flow")
        #expect(crashed.map(\.id) == ["com.example.synthetic"])
        #expect(crashed.map(\.name) == ["Synthetic"])
        #expect(installed.crashedModules([far], executable: "Flow").isEmpty)
        let inFlow = callStackTree(top: UUID(), image: UUID(), imageName: "Flow", frames: 1, module: uuid)
        #expect(installed.crashedModules([inFlow], executable: "Flow").isEmpty)
    }

    /// Two modules ship the same library: a crash in it tells neither, and the frames below it decide.
    @Test func sharedImageTellsNoModule() async throws {
        let shared = try await TestModule()
        // Another build: a define that changes the code.
        let own = try await TestModule(defines: ["TEST_ACTIVATE_FAILS"])
        for (id, fixture) in [("com.example.one", shared), ("com.example.two", shared), ("com.example.own", own)] {
            let version = directory.appending(path: "\(id)/1.0.0", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: version.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: fixture.root, to: version)
            let manifest = ["id": id, "name": id, "version": "1.0.0", "abi": 0] as [String: Any]
            try JSONSerialization.data(withJSONObject: manifest).write(to: version.appending(path: "Contents/flowmodule.json"))
            try Data(#"{"active": "1.0.0"}"#.utf8).write(to: version.deletingLastPathComponent().appending(path: "receipt.json"))
        }
        let sharedUUID = try #require(shared.bundle.imageUUIDs().first)
        let ownUUID = try #require(own.bundle.imageUUIDs().first)
        #expect(sharedUUID != ownUUID)

        let installed = InstalledModules(directory: directory)
        let inShared = callStackTree(top: sharedUUID, image: UUID(), frames: 1, module: UUID())
        #expect(installed.crashedModules([inShared], executable: "Flow").isEmpty)
        let below = callStackTree(top: sharedUUID, image: UUID(), frames: 1, module: ownUUID)
        #expect(installed.crashedModules([below], executable: "Flow").map(\.id) == ["com.example.own"])
    }
}
