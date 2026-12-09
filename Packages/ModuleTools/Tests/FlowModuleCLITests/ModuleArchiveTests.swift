@testable import FlowModuleCLI
import FlowModuleFormat
import Foundation
import Testing

struct ModuleArchiveTests {
    @Test func extractsWhatItCreates() throws {
        let directory = try TemporaryDirectory()
        try directory.write("text", to: "bundle/Contents/Resources/file.txt")
        try FileManager.default.createSymbolicLink(atPath: directory.url("bundle/Contents/Resources/link").path, withDestinationPath: "file.txt")
        let archive = directory.url("a.flowmodule")
        try ModuleArchive.create(from: directory.url("bundle"), at: archive)

        let entries = try ModuleArchive.entries(of: archive)
        #expect(Set(entries.map(\.name)) == ["Contents/", "Contents/Resources/", "Contents/Resources/file.txt", "Contents/Resources/link"])
        #expect(entries.filter(\.isSymbolicLink).map(\.name) == ["Contents/Resources/link"])

        let extracted = directory.url("extracted")
        try ModuleArchive.extract(archive, to: extracted)
        #expect(try String(contentsOf: extracted.appending(path: "Contents/Resources/file.txt"), encoding: .utf8) == "text")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: extracted.appending(path: "Contents/Resources/link").path) == "file.txt")
    }

    /// `verify` names the archive in the format's rejection.
    @Test func verifyNamesTheRejectedArchive() throws {
        let directory = try TemporaryDirectory()
        let archive = directory.url("a.flowmodule")
        try Data("not a zip".utf8).write(to: archive)
        #expect(throws: ToolError("a.flowmodule: invalid archive: not a zip archive whose entries cover every byte")) {
            try ModuleVerifier.verify(archive)
        }
    }
}
