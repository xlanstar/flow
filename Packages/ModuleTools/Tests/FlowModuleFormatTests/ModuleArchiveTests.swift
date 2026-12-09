@testable import FlowModuleFormat
import Foundation
import Testing

struct ModuleArchiveTests {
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
        let directory = try ArchiveDirectory()
        let file = directory.url.appending(path: "a.flowmodule")
        try Data("not a zip".utf8).write(to: file)
        #expect(throws: ModuleFormatError.invalidArchive("not a zip archive whose entries cover every byte")) {
            try ModuleArchive.entries(of: file)
        }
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
        let directory = try ArchiveDirectory()
        let archive = directory.url.appending(path: "a.flowmodule")
        let output = directory.url.appending(path: "out")
        try handMadeZip(entries.map { (name: $0.0, isSymbolicLink: $0.1) }).write(to: archive)
        #expect(throws: ModuleFormatError.unsafePath(unsafe)) { try ModuleArchive.extract(archive, to: output) }
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }
}

/// A temporary directory for one test, removed with the fixture.
final class ArchiveDirectory {
    let url = FileManager.default.temporaryDirectory.appending(path: "FlowModuleFormatTests-\(UUID().uuidString)", directoryHint: .isDirectory)

    init() throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}

/// A zip of empty `entries` written by hand, for archives no tool writes; `madeBy` is the zipper's system (3: Unix).
func handMadeZip(_ entries: [(name: String, isSymbolicLink: Bool)], madeBy: Int = 3) -> Data {
    var local = Data()
    var central = Data()
    func append16(_ value: Int, to data: inout Data) { data.append(contentsOf: [UInt8(value & 0xFF), UInt8(value >> 8 & 0xFF)]) }
    func append32(_ value: Int, to data: inout Data) {
        append16(value & 0xFFFF, to: &data)
        append16(value >> 16 & 0xFFFF, to: &data)
    }
    for entry in entries {
        let name = Data(entry.name.utf8)
        let offset = local.count
        append32(0x0403_4B50, to: &local)
        for value in [20, 0, 0, 0, 0] { append16(value, to: &local) }
        for _ in 0..<3 { append32(0, to: &local) }
        append16(name.count, to: &local)
        append16(0, to: &local)
        local.append(name)

        append32(0x0201_4B50, to: &central)
        for value in [madeBy << 8 | 20, 20, 0, 0, 0, 0] { append16(value, to: &central) }
        for _ in 0..<3 { append32(0, to: &central) }
        for value in [name.count, 0, 0, 0, 0] { append16(value, to: &central) }
        append32((entry.isSymbolicLink ? 0o120755 : 0o100644) << 16, to: &central)
        append32(offset, to: &central)
        central.append(name)
    }
    var end = Data()
    append32(0x0605_4B50, to: &end)
    for value in [0, 0, entries.count, entries.count] { append16(value, to: &end) }
    append32(central.count, to: &end)
    append32(local.count, to: &end)
    append16(0, to: &end)
    return local + central + end
}
