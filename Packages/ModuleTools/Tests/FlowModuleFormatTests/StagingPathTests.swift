import FlowModuleFormat
import Foundation
import Testing

struct StagingPathTests {
    @Test(arguments: ["Contents/flowmodule.json", "Contents/MacOS/", "a..b/c", "./Contents"])
    func acceptsEntry(_ name: String) throws {
        try StagingPath.checkEntry(name)
    }

    @Test(arguments: ["/etc/passwd", "..", "../x", "Contents/../../x", "Contents/.."])
    func rejectsEntry(_ name: String) {
        #expect(throws: ModuleFormatError.unsafePath(name)) { try StagingPath.checkEntry(name) }
    }

    /// A directory with `Contents/Frameworks/Lib.framework` and a symlink at `Contents/Resources/link`.
    private func tree(link target: String, body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let framework = root.appending(path: "Contents/Frameworks/Lib.framework/Versions/A", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: framework, withIntermediateDirectories: true)
        try Data().write(to: framework.appending(path: "Lib"))
        try FileManager.default.createDirectory(at: root.appending(path: "Contents/Resources"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: root.appending(path: "Contents/Resources/link").path, withDestinationPath: target)
        try body(root)
    }

    @Test(arguments: ["../Frameworks/Lib.framework/Versions/A/Lib", "../Frameworks/Lib.framework", ".", "../../Contents"])
    func acceptsLinkInside(_ target: String) throws {
        try tree(link: target) { root in try StagingPath.checkTree(at: root) }
    }

    @Test(arguments: ["/etc", "../../..", "../../../missing", "../../Contents/../..", "missing", "link"])
    func rejectsLinkOutside(_ target: String) throws {
        try tree(link: target) { root in
            #expect(throws: ModuleFormatError.unsafePath("Contents/Resources/link")) { try StagingPath.checkTree(at: root) }
        }
    }

    /// `up` stays inside lexically, but `link` resolves to `Contents`, so `up` resolves above the root; a dangling `up`
    /// would too once its target exists.
    @Test(arguments: ["link/../../..", "link/../../../missing"])
    func rejectsLinkOutsideThroughAnotherLink(_ target: String) throws {
        try tree(link: "..") { root in
            let up = root.appending(path: "Contents/Resources/up")
            try FileManager.default.createSymbolicLink(atPath: up.path, withDestinationPath: target)
            #expect(throws: ModuleFormatError.unsafePath("Contents/Resources/up")) { try StagingPath.checkTree(at: root) }
        }
    }
}
