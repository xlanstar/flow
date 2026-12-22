import FlowModuleFormat
import Foundation

/// `flow-module catalog lint`: checks Community Modules' list and, unless offline, downloads each module it lists to
/// check its SHA-256, check it as `verify` does, whose warnings are problems here: a listed module names a license, so it
/// carries it; and compare its manifest with the entry (docs/architecture/modules.md#community-modules).
struct CatalogLint: Equatable {
    let file: URL
    /// Checks the list only.
    let offline: Bool

    /// Downloads `url` to the file `destination`, making its directory.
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
            do throws(ToolError) {
                if !offline { try check(entry, download: download) }
                report("\(entry.id) \(entry.version): \(offline ? "listed" : "ok")")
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
        try download(entry.url, archive)
        let sha256 = try Checksum.sha256(of: archive)
        guard sha256 == entry.sha256 else { throw ToolError("the download's SHA-256 is \(sha256)") }
        var warnings: [String] = []
        let manifest = try ModuleVerifier.verify(archive) { warnings.append($0) }
        guard warnings.isEmpty else { throw ToolError(warnings.joined(separator: "; ")) }
        var mismatches: [String] = []
        func compare(_ key: String, _ listed: String, _ actual: String?) {
            if actual != listed { mismatches.append("\(key) \(actual ?? "none")") }
        }
        compare("id", entry.id, manifest.id)
        compare("name", entry.name, manifest.name)
        compare("version", entry.version.description, manifest.version.description)
        compare("abi", "\(entry.abi)", "\(manifest.abi)")
        compare("license", entry.license, manifest.license)
        compare("repository", entry.repository.absoluteString, manifest.repository?.absoluteString)
        guard mismatches.isEmpty else { throw ToolError("the module's flowmodule.json has \(mismatches.joined(separator: ", "))") }
    }

    /// With curl, https only, also when redirected.
    static func curl(_ url: URL, to destination: URL) throws(ToolError) {
        try Tool.run(
            "/usr/bin/curl",
            ["--fail", "--silent", "--show-error", "--location", "--proto", "=https", "--create-dirs", "--output", destination.path, url.absoluteString]
        )
    }
}
