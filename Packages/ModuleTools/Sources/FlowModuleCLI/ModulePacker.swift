import FlowModuleFormat
import Foundation

/// Files a bundle carries besides the manifest and the binary.
struct BundleContents: Equatable {
    /// Copied as `Contents/Resources/`.
    var resources: URL?
    /// Files and folders copied into `Contents/Resources/`: the targets' resources that `build` finds.
    var resourceItems: [URL] = []
    /// Copied into `Contents/Resources/`: the project's `LicenseFile.files`.
    var licenses: [URL] = []
    /// Dylibs the binary loads through `@loader_path/../Frameworks/`, copied into `Contents/Frameworks/`.
    var frameworks: [URL] = []
}

/// Lays out a `.flowmodule` from a built binary and a manifest, signs it ad hoc, and checks it as `verify` does.
struct ModulePacker: Equatable {
    var binary: URL
    var manifest: URL
    var contents = BundleContents()
    /// Strips the copy of `binary` of its local symbols, which only crash reports and debuggers use; exported ones, and the
    /// ObjC and Swift metadata, which are not symbols, stay.
    var stripsLocalSymbols = false

    /// Reads and checks the manifest.
    static func readManifest(_ url: URL) throws(ToolError) -> ModuleManifest {
        guard FileManager.default.fileExists(atPath: url.path) else { throw ToolError("no manifest at \(url.path)") }
        do {
            return try ModuleManifest(json: Data(contentsOf: url))
        } catch let error as ModuleFormatError {
            // The description names flowmodule.json, the manifest in a bundle.
            let text = error.description
            let prefix = "flowmodule.json "
            throw ToolError(text.hasPrefix(prefix) ? "\(url.lastPathComponent) \(text.dropFirst(prefix.count))" : "\(url.lastPathComponent): \(text)")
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
        if let duplicate = Self.duplicate(in: names) { throw ToolError("two frameworks named \(duplicate)") }
        let resourceItems = contents.resourceItems + contents.licenses
        let resourceNames = resourceItems.map(\.lastPathComponent)
            + (contents.resources.flatMap { try? FileManager.default.contentsOfDirectory(atPath: $0.path) } ?? [])
        if let duplicate = Self.duplicate(in: resourceNames) { throw ToolError("two resources named \(duplicate)") }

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
            try copyResources(resourceItems, to: contentsDirectory.appending(path: "Resources", directoryHint: .isDirectory))
        } catch {
            throw ToolError("cannot write \(directory.path): \(error.localizedDescription)")
        }
        if stripsLocalSymbols { try Tool.run("/usr/bin/strip", ["-x", module.path]) }
        // Re-signed after the copy, which a build may have changed (or never signed); dependencies before the binary.
        for file in frameworks.map({ frameworksDirectory.appending(path: $0.lastPathComponent) }) + [module] {
            try Tool.run("/usr/bin/codesign", ["--force", "--sign", "-", file.path])
        }
        return try Self.validate(directory, for: host)
    }

    /// Copies `contents.resources` as `directory`, and `resourceItems` into it.
    private func copyResources(_ resourceItems: [URL], to directory: URL) throws {
        let files = FileManager.default
        if let resources = contents.resources { try files.copyItem(at: resources, to: directory) }
        if !resourceItems.isEmpty { try files.createDirectory(at: directory, withIntermediateDirectories: true) }
        for item in resourceItems {
            // Such as the LICENSE of a repository's root, linked from each module's folder.
            try files.copyItem(at: item.resolvingSymlinksInPath(), to: directory.appending(path: item.lastPathComponent))
        }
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

    private static func duplicate(in names: [String]) -> String? {
        names.first { name in names.count { $0 == name } > 1 }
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
            throw describe(error, host: host)
        }
    }

    /// Throws unless `host` loads modules of `manifest`'s ABI and capabilities, as `validate` does, before a build.
    static func check(_ manifest: ModuleManifest, for host: HostSupport) throws(ToolError) {
        do {
            try host.check(manifest)
        } catch {
            throw describe(error, host: host)
        }
    }

    /// A missing capability is a typo or one that a flow-module older than the module's SDK does not know: names
    /// spelled like one `host` has get a suggestion, and every one the list `host` supports.
    private static func describe(_ error: ModuleFormatError, host: HostSupport) -> ToolError {
        guard case .missingCapabilities(let missing) = error else { return ToolError(error.description) }
        let named = missing.map { name in
            host.capabilities.sorted().first { editDistance($0, name) <= 2 }.map { "\(name) (did you mean \($0)?)" } ?? name
        }
        return ToolError("""
        \(ModuleFormatError.missingCapabilities(named)); this flow-module supports \(Invocation.list(host.capabilities)) \
        and may be older than the module's SDK
        """)
    }

    /// Levenshtein distance.
    static func editDistance(_ first: String, _ second: String) -> Int {
        let second = Array(second)
        var row = Array(0...second.count)
        for (index, character) in first.enumerated() {
            var previous = row[0]
            row[0] = index + 1
            for column in second.indices {
                let replaced = previous + (character == second[column] ? 0 : 1)
                previous = row[column + 1]
                row[column + 1] = min(replaced, row[column] + 1, previous + 1)
            }
        }
        return row[second.count]
    }
}
