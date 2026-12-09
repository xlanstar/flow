import FlowModuleFormat
import Foundation

extension ModuleArchive {
    /// Zips `bundle`'s contents into `archive`, replacing a file there; without resource forks, extended attributes,
    /// and ACLs, which a `.flowmodule` does not carry.
    static func create(from bundle: URL, at archive: URL) throws(ToolError) {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: archive.path, isDirectory: &isDirectory) {
            // Never a directory given by mistake as the output (`--output .`).
            guard !isDirectory.boolValue else { throw ToolError("\(archive.path) is a directory") }
            do {
                try FileManager.default.removeItem(at: archive)
            } catch {
                throw ToolError("cannot replace \(archive.path): \(error.localizedDescription)")
            }
        }
        try Tool.run("/usr/bin/ditto", ["-c", "-k", "--norsrc", "--noextattr", "--noqtn", "--noacl", bundle.path, archive.path])
    }
}
