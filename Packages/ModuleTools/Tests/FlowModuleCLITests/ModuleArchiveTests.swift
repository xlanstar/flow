@testable import FlowModuleCLI
import Foundation
import Testing

struct ModuleArchiveTests {
    @Test func readsTheEntriesDittoWrites() throws {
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

    /// A link is a link whatever system the zipper names.
    @Test(arguments: [3, 0])
    func readsAHandMadeZip(madeBy: Int) {
        let entries = ModuleArchive.entries(in: handMadeZip([("Contents/flowmodule.json", false), ("Contents/link", true)], madeBy: madeBy))
        #expect(entries == [.init(name: "Contents/flowmodule.json", isSymbolicLink: false), .init(name: "Contents/link", isSymbolicLink: true)])
    }

    /// Bytes the central directory does not account for could hold entries an extractor reading local records sees.
    @Test func rejectsBytesOutsideTheEntries() {
        let zip = handMadeZip([("Contents/flowmodule.json", false), ("Contents/MacOS/a.dylib", false)])
        #expect(ModuleArchive.entries(in: zip) != nil)
        var commented = zip
        commented[commented.count - 2] = 4
        commented.append(contentsOf: Array("note".utf8))
        #expect(ModuleArchive.entries(in: commented) == nil)
        #expect(ModuleArchive.entries(in: Data("PK\u{3}\u{4}hidden".utf8) + zip) == nil)
        var renamed = zip
        renamed[30] = UInt8(ascii: "X")
        #expect(ModuleArchive.entries(in: renamed) == nil)
    }

    @Test func rejectsWhatIsNotAZip() throws {
        let directory = try TemporaryDirectory()
        let file = try directory.write("not a zip", to: "a.flowmodule")
        #expect(throws: ToolError("a.flowmodule is not a zip archive flow-module reads")) { try ModuleArchive.entries(of: file) }
        var truncated = handMadeZip([("Contents/flowmodule.json", false)])
        truncated.removeLast(30)
        #expect(ModuleArchive.entries(in: truncated) == nil)
    }

    /// Archives with an entry that is unsafe, and that entry.
    static let unsafeEntries: [(entries: [(String, Bool)], unsafe: String)] = [
        ([("../evil", false)], "../evil"),
        ([("/tmp/evil", false)], "/tmp/evil"),
        ([("Contents/../../evil", false)], "Contents/../../evil"),
        ([("Contents/link", true), ("Contents/link/evil", false)], "Contents/link/evil"),
        ([("Contents/x", true), ("Contents/X/evil", false)], "Contents/X/evil"),
        ([("Contents/x", true), ("Contents/./x/evil", false)], "Contents/./x/evil"),
        ([("Contents/x", true), ("Contents//x/evil", false)], "Contents//x/evil"),
        ([("Contents/\u{E9}", true), ("Contents/e\u{301}/evil", false)], "Contents/e\u{301}/evil"),
        ([("Contents/x", true), ("contents/X", false)], "contents/X"),
        ([("Contents/a", false), ("Contents/A", false)], "Contents/A"),
        ([("./", false)], "./"),
    ]

    /// Entries that would be written outside the directory, or through a link as APFS resolves names (ignoring case
    /// and Unicode normalization): ditto never runs.
    @Test(arguments: unsafeEntries)
    func rejectsUnsafeEntries(entries: [(String, Bool)], unsafe: String) throws {
        let directory = try TemporaryDirectory()
        let archive = directory.url("a.flowmodule")
        try handMadeZip(entries.map { (name: $0.0, isSymbolicLink: $0.1) }).write(to: archive)
        #expect(throws: ToolError("a.flowmodule: unsafe path \(unsafe)")) { try ModuleArchive.extract(archive, to: directory.url("out")) }
        #expect(!FileManager.default.fileExists(atPath: directory.url("out").path))
    }
}
