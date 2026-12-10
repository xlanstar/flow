import FlowTestSupport
import Foundation
import Testing

/// `TemporaryModuleStorage` removes its directory once released, also after a throw.
@MainActor
struct TemporaryModuleStorageTests {
    func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
    }

    @Test func removesItsDirectoryOnceReleased() throws {
        var storage: TemporaryModuleStorage? = TemporaryModuleStorage()
        let url = try #require(storage).url
        #expect(!exists(url), "Not made before directory()")
        try Data("x".utf8).write(to: #require(storage).directory().appending(path: "file"))
        #expect(exists(url.appending(path: "file")))
        storage = nil
        #expect(!exists(url))
    }

    @Test func removesTheRegistrarsDirectoryAfterAThrow() throws {
        struct Failure: Error {}
        var url: URL?
        #expect(throws: Failure.self) {
            let registrar = RecordingComponentRegistrar()
            url = try registrar.storage.directory()
            throw Failure()
        }
        #expect(try !exists(#require(url)))
    }

    @Test func makesItsDirectoryInTheParentGiven() throws {
        let parent = FileManager.default.temporaryDirectory.appending(path: "TemporaryModuleStorageTests-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: parent) }
        #expect(try TemporaryModuleStorage(in: parent).directory().deletingLastPathComponent().standardizedFileURL == parent.standardizedFileURL)
    }
}
