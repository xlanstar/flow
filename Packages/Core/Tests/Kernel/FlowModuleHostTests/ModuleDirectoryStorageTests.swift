import FlowComponents
import FlowController
import FlowModuleAPI
import FlowModuleHost
import Foundation
import Testing

/// Keeps its storage without using it, as a module that stores files only on import does.
private final class StoringModule: FlowModule {
    static let id = "test.storing"
    static let name = "Storing"
    @MainActor static var storage: (any ModuleStorage)?
    init() {}
    func activate(_ context: ModuleContext) throws {
        Self.storage = try context.storage
    }
    func deactivate() {}
}

private final class OtherStoringModule: FlowModule {
    static let id = "test.otherstoring"
    static let name = "OtherStoring"
    @MainActor static var storage: (any ModuleStorage)?
    init() {}
    func activate(_ context: ModuleContext) throws {
        Self.storage = try context.storage
    }
    func deactivate() {}
}

/// `ModuleContext.storage` from `ModuleDirectoryStorage` (docs/architecture/modules.md#module-api).
@MainActor
@Suite(.serialized)
struct ModuleDirectoryStorageTests {
    let root = FileManager.default.temporaryDirectory.appending(path: "ModuleDirectoryStorageTests-\(UUID())")

    let player = PlayerController()

    func activate(_ entries: [ModuleEntry], registries: [RegistryProvider]) -> ModuleHost {
        let player = player
        let host = ModuleHost(
            entries: entries,
            store: ComponentStore(),
            player: player,
            vocabulary: { player.makeRegistrar(owner: $0.owner.id) },
            required: [],
            registries: registries
        )
        host.activateAll()
        return host
    }

    func activate() {
        _ = activate(
            [ModuleEntry(StoringModule.self), ModuleEntry(OtherStoringModule.self)],
            registries: [ModuleDirectoryStorage.provider(root: root)]
        )
    }

    @Test func directoryIsMadeOnFirstUse() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        activate()
        // Activating touches no disk (PERF-02).
        #expect(!FileManager.default.fileExists(atPath: root.path(percentEncoded: false)))
        let directory = try #require(StoringModule.storage).directory()
        #expect(directory == root.appending(path: StoringModule.id, directoryHint: .isDirectory))
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: directory.path(percentEncoded: false), isDirectory: &isDirectory))
        #expect(isDirectory.boolValue)
        // Again, with the directory there.
        #expect(try StoringModule.storage?.directory() == directory)
    }

    @Test func modulesHaveSeparateDirectories() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        activate()
        let mine = try #require(StoringModule.storage).directory()
        let other = try #require(OtherStoringModule.storage).directory()
        #expect(mine != other)
        try Data("script".utf8).write(to: mine.appending(path: "a.vpy"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: other.path(percentEncoded: false)).isEmpty)
    }

    @Test(arguments: ["", ".", "..", "../escape", "a/b"])
    func idThatIsNotOneComponentIsRejected(id: String) {
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(throws: CocoaError.self) { try ModuleDirectoryStorage(root: root, moduleID: id).directory() }
        #expect(!FileManager.default.fileExists(atPath: root.path(percentEncoded: false)))
    }

    @Test func hostWithoutStorageIsUnavailable() {
        let host = activate([ModuleEntry(StoringModule.self)], registries: [])
        #expect(host.modules.first?.failure?.contains("unavailable") == true)
    }
}
