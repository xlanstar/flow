import FlowModuleFormat
import Foundation

/// `flow-module catalog lint`: checks Community Modules' list and, unless offline, downloads each module it lists to
/// check its SHA-256, check it as `verify` does, and compare its manifest with the entry
/// (docs/architecture/modules.md#community-modules).
struct CatalogLint: Equatable {
    let file: URL
    /// Checks the list only.
    let offline: Bool

    /// Downloads `url` to the file `destination`.
    typealias Download = (_ url: URL, _ destination: URL) throws(ToolError) -> Void

    /// Reports `<id> <version>: ok` for each module that checks out, then throws every problem, if any.
    func run(download: Download = Self.curl, report: (String) -> Void = { print($0) }) throws(ToolError) {
        let catalog: ModuleCatalog
        do {
            catalog = try ModuleCatalog(json: Data(contentsOf: file))
        } catch let error as ModuleFormatError {
            throw ToolError("\(file.lastPathComponent): \(error)")
        } catch {
            throw ToolError("cannot read \(file.path): \(error.localizedDescription)")
        }
        var problems = catalog.problems.map { "\(file.lastPathComponent): \($0)" }
        for entry in catalog.modules {
            if offline {
                report("\(entry.id) \(entry.version): listed")
                continue
            }
            do throws(ToolError) {
                try check(entry, download: download)
                report("\(entry.id) \(entry.version): ok")
            } catch {
                problems.append("\(entry.id) \(entry.version): \(error)")
            }
        }
        guard problems.isEmpty else { throw ToolError(problems.joined(separator: "\n")) }
    }

    private func check(_ entry: ModuleCatalog.Entry, download: Download) throws(ToolError) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "flow-module-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = directory.appending(path: "\(entry.id)-\(entry.version).flowmodule")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw ToolError(error.localizedDescription)
        }
        try download(entry.url, archive)
        let sha256 = try Checksum.sha256(of: archive)
        guard sha256 == entry.sha256 else { throw ToolError("the download's SHA-256 is \(sha256)") }
        let mismatches = try Self.mismatches(of: entry, ModuleVerifier.verify(archive))
        guard mismatches.isEmpty else { throw ToolError(mismatches.joined(separator: "; ")) }
    }

    /// How the manifest of `entry`'s download differs from it; empty if it matches.
    static func mismatches(of entry: ModuleCatalog.Entry, _ manifest: ModuleManifest) -> [String] {
        var keys: [String] = []
        if manifest.id != entry.id { keys.append("id \(manifest.id)") }
        if manifest.name != entry.name { keys.append("name \(manifest.name)") }
        if manifest.version != entry.version { keys.append("version \(manifest.version)") }
        if manifest.abi != entry.abi { keys.append("abi \(manifest.abi)") }
        if manifest.license != entry.license { keys.append("license \(manifest.license ?? "none")") }
        if manifest.repository != entry.repository { keys.append("repository \(manifest.repository?.absoluteString ?? "none")") }
        return keys.map { "the module's flowmodule.json has \($0)" }
    }

    /// With curl, https only, also when redirected.
    static func curl(_ url: URL, to destination: URL) throws(ToolError) {
        try Tool.run(
            "/usr/bin/curl",
            ["--fail", "--silent", "--show-error", "--location", "--proto", "=https", "--output", destination.path, url.absoluteString]
        )
    }
}
