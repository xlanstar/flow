import FlowModuleFormat
import Foundation

/// Files a bundle carries besides the manifest and the binary.
struct BundleContents: Equatable {
    /// Copied as `Contents/Resources/`.
    var resources: URL?
    /// Dylibs the binary loads through `@loader_path/../Frameworks/`, copied into `Contents/Frameworks/`.
    var frameworks: [URL] = []
}

/// Lays out a `.flowmodule` from a built binary and a manifest, signs it ad hoc, and checks it as `verify` does.
struct ModulePacker: Equatable {
    var binary: URL
    var manifest: URL
    var contents = BundleContents()

    /// Reads and checks the manifest.
    static func readManifest(_ url: URL) throws(ToolError) -> ModuleManifest {
        guard FileManager.default.fileExists(atPath: url.path) else { throw ToolError("no manifest at \(url.path)") }
        do {
            return try ModuleManifest(json: Data(contentsOf: url))
        } catch let error as ModuleFormatError {
            throw ToolError("\(url.lastPathComponent): \(error)")
        } catch {
            throw ToolError("cannot read \(url.path): \(error.localizedDescription)")
        }
    }

    /// Writes the bundle to `directory`, replacing it, and validates it for `host`.
    func makeBundle(at directory: URL, host: HostSupport = .flow) throws(ToolError) -> ModuleBundle {
        _ = try Self.readManifest(manifest)
        // A symlink would be copied as the link.
        let binary = binary.resolvingSymlinksInPath()
        guard binary.pathExtension == "dylib" else { throw ToolError("\(binary.lastPathComponent) is not a .dylib") }
        let frameworks = contents.frameworks.map { $0.resolvingSymlinksInPath() }
        let names = frameworks.map(\.lastPathComponent)
        if let duplicate = names.first(where: { name in names.count { $0 == name } > 1 }) {
            throw ToolError("two frameworks named \(duplicate)")
        }

        let files = FileManager.default
        let contentsDirectory = directory.appending(path: "Contents", directoryHint: .isDirectory)
        let module = contentsDirectory.appending(path: "MacOS/\(binary.lastPathComponent)")
        let frameworksDirectory = contentsDirectory.appending(path: "Frameworks", directoryHint: .isDirectory)
        do {
            try? files.removeItem(at: directory)
            try files.createDirectory(at: module.deletingLastPathComponent(), withIntermediateDirectories: true)
            try files.copyItem(at: manifest, to: directory.appending(path: ModuleManifest.path))
            try files.copyItem(at: binary, to: module)
            if !frameworks.isEmpty { try files.createDirectory(at: frameworksDirectory, withIntermediateDirectories: true) }
            for framework in frameworks {
                try files.copyItem(at: framework, to: frameworksDirectory.appending(path: framework.lastPathComponent))
            }
            if let resources = contents.resources {
                try files.copyItem(at: resources, to: contentsDirectory.appending(path: "Resources", directoryHint: .isDirectory))
            }
        } catch {
            throw ToolError("cannot write \(directory.path): \(error.localizedDescription)")
        }
        // Re-signed after the copy, which a build may have changed (or never signed); dependencies before the binary.
        for file in frameworks.map({ frameworksDirectory.appending(path: $0.lastPathComponent) }) + [module] {
            try Tool.run("/usr/bin/codesign", ["--force", "--sign", "-", file.path])
        }
        return try Self.validate(directory, for: host)
    }

    /// Packs into `output`, or `<id>-<version>.flowmodule` in `defaultDirectory`; returns the bundle and the archive.
    func pack(to output: URL?, defaultDirectory: URL, host: HostSupport = .flow) throws(ToolError) -> (bundle: ModuleBundle, archive: URL) {
        let staging = FileManager.default.temporaryDirectory.appending(path: "flow-module-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: staging) }
        let bundle = try makeBundle(at: staging, host: host)
        let archive = output ?? Self.archiveURL(for: bundle.manifest, in: defaultDirectory)
        try ModuleArchive.create(from: staging, at: archive)
        return (bundle, archive)
    }

    static func archiveURL(for manifest: ModuleManifest, in directory: URL) -> URL {
        directory.appending(path: "\(manifest.id)-\(manifest.version).flowmodule")
    }

    /// The bundle at `directory`, validated for `host`.
    static func validate(_ directory: URL, for host: HostSupport) throws(ToolError) -> ModuleBundle {
        do {
            let bundle = try ModuleBundle(at: directory)
            try bundle.validate(for: host)
            return bundle
        } catch {
            throw ToolError(error.description)
        }
    }
}
