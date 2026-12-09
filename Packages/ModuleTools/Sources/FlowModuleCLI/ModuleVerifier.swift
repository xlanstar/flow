import FlowModuleFormat
import Foundation

/// `flow-module verify`: the checks of `FlowModuleFormat`, on a `.flowmodule` file or an extracted bundle.
enum ModuleVerifier {
    /// Validates the bundle at `url`, a directory, or extracts the `.flowmodule` file at `url` first; returns its manifest.
    static func verify(_ url: URL, host: HostSupport = .flow) throws(ToolError) -> ModuleManifest {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { throw ToolError("no such file: \(url.path)") }
        if isDirectory.boolValue { return try ModulePacker.validate(url, for: host).manifest }
        return try withExtracted(url) { bundle throws(ToolError) in try ModulePacker.validate(bundle, for: host).manifest }
    }

    /// Calls `body` with the `.flowmodule` file at `archive` extracted into a temporary directory, removed afterwards.
    static func withExtracted<Result>(_ archive: URL, _ body: (URL) throws(ToolError) -> Result) throws(ToolError) -> Result {
        let directory = FileManager.default.temporaryDirectory.appending(path: "flow-module-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            try ModuleArchive.extract(archive, to: directory)
        } catch {
            throw ToolError("\(archive.lastPathComponent): \(error)")
        }
        return try body(directory)
    }
}
