import FlowModuleFormat
import Foundation

/// `flow-module verify`: the checks of `FlowModuleFormat`, on a `.flowmodule` file or an extracted bundle.
enum ModuleVerifier {
    /// Validates the bundle at `url`, a directory, or extracts the `.flowmodule` file at `url` first; returns its manifest.
    /// Calls `warn` with what Flow accepts but others may not: no LICENSE.
    static func verify(_ url: URL, host: HostSupport = .flow, warn: (String) -> Void = { _ in }) throws(ToolError) -> ModuleManifest {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { throw ToolError("no such file: \(url.path)") }
        func verified(_ bundle: URL) throws(ToolError) -> ModuleManifest {
            let manifest = try ModulePacker.validate(bundle, for: host).manifest
            if let warning = LicenseFile.warning(for: bundle) { warn(warning) }
            return manifest
        }
        return try isDirectory.boolValue ? verified(url) : withExtracted(url, verified)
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
