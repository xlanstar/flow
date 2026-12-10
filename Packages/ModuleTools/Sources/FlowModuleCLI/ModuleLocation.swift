import FlowModuleFormat
import Foundation

/// The module `verify`, `test`, and `install` take: a file given, or the one `build` wrote for a project.
enum ModuleLocation: Equatable {
    /// A `.flowmodule` file or a bundle directory.
    case file(URL)
    /// `.build/flow-module/<id>-<version>.flowmodule` of the project at the URL, by its `flowmodule.json`.
    case project(URL)

    func url() throws(ToolError) -> URL {
        switch self {
        case .file(let url):
            return url
        case .project(let directory):
            let manifest = directory.appending(path: PackageBuilder.manifestName)
            guard FileManager.default.fileExists(atPath: manifest.path) else {
                throw ToolError("give a module, or run this in a project: no \(PackageBuilder.manifestName) in \(directory.path)")
            }
            let archive = try PackageBuilder.archiveURL(for: ModulePacker.readManifest(manifest), in: directory)
            guard FileManager.default.fileExists(atPath: archive.path) else {
                let path = archive.path.dropFirst(directory.path.count).drop { $0 == "/" }
                throw ToolError("no \(path) in \(directory.path): build it first with flow-module build")
            }
            return archive
        }
    }
}
