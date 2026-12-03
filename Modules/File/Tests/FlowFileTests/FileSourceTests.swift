@testable import FlowFile
import FlowModuleAPI
import FlowTestSupport
import Foundation
import Testing

struct FileSourceTests {
    private func temporaryFile(_ bytes: [UInt8]) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "FlowFileTests-\(UUID().uuidString).bin")
        try Data(bytes).write(to: url)
        return url
    }

    @Test func readsAtOffsets() throws {
        let url = try temporaryFile(Array(0..<100))
        defer { try? FileManager.default.removeItem(at: url) }
        let source = try FileSourceFactory().open(url)
        #expect(source.isSeekable)
        #expect(source.length == 100)

        var buffer = [UInt8](repeating: 0, count: 8)
        let count = try buffer.withUnsafeMutableBytes { try source.read(into: $0, at: 90) }
        #expect(count == 8)
        #expect(buffer == Array(90..<98))

        let tail = try buffer.withUnsafeMutableBytes { try source.read(into: $0, at: 96) }
        #expect(tail == 4)
        let end = try buffer.withUnsafeMutableBytes { try source.read(into: $0, at: 100) }
        #expect(end == 0)
    }

    @Test func missingFileThrows() {
        #expect(throws: FileSourceError.self) {
            try FileSource(url: URL(filePath: "/nonexistent/flow-\(UUID().uuidString)"))
        }
    }

    @Test func rejectsDirectoriesAndOtherSchemes() throws {
        #expect(throws: FileSourceError.self) { try FileSource(url: FileManager.default.temporaryDirectory) }
        #expect(throws: try FileSourceError.notAFileURL(#require(URL(string: "https://example.com/a.mp4")))) {
            try FileSource(url: #require(URL(string: "https://example.com/a.mp4")))
        }
    }

    @MainActor
    @Test func moduleRegistersFileScheme() throws {
        let registrar = RecordingComponentRegistrar()
        try FileModule().activate(registrar.context)
        #expect(registrar.mediaSources.map(\.schemes) == [["file"]])
    }
}
