@_spi(Benchmark) @testable import FlowComposition
import FlowEngine
import FlowModuleAPI
import FlowModuleHost
import FlowPlayerAPI
import Foundation
import Testing

/// Keeps `ModuleContext.storage` if the host provides one.
private final class StoringModule: FlowModule {
    static let id = "test.storing"
    static let name = "Storing"
    @MainActor static var storage: (any ModuleStorage)?
    init() {}
    func activate(_ context: ModuleContext) throws {
        Self.storage = try? context.storage
    }

    func deactivate() {}
}

/// How `FlowPlayer` wires `ModuleContext.storage` (docs/architecture/modules.md#module-api).
@MainActor
@Suite(.serialized)
struct ModuleStorageTests {
    @Test func appKeepsModuleFilesInApplicationSupport() {
        let path = FlowPlayer.moduleStorageDirectory.path(percentEncoded: false)
        #expect(path.hasSuffix("/Library/Application Support/dev.lanstar.flow/Modules/"))
    }

    @Test func eachModuleGetsItsDirectoryUnderTheRoot() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ModuleStorageTests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        StoringModule.storage = nil
        let player = try FlowPlayer(
            modules: [ModuleEntry(StoringModule.self)],
            external: [],
            safeMode: false,
            vocabulary: FrontendVocabulary(),
            configuration: EngineConfiguration(),
            required: [],
            settingsDirectory: nil,
            moduleStorageDirectory: root
        )
        #expect(!FileManager.default.fileExists(atPath: root.path(percentEncoded: false)), "Nothing made at launch")
        let directory = try #require(StoringModule.storage).directory()
        #expect(directory == root.appending(path: StoringModule.id, directoryHint: .isDirectory))
        await player.shutdown()
    }

    @Test func benchmarkPlayerKeepsNoModuleFiles() async throws {
        StoringModule.storage = nil
        let player = try FlowPlayer(modules: [ModuleEntry(StoringModule.self)], required: [])
        #expect(StoringModule.storage == nil)
        await player.shutdown()
    }
}
