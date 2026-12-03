import FlowModuleFormat
import Foundation

/// `flow-module build`: builds a SwiftPM package's dynamic library for arm64 in release and packs it with the package's
/// `flowmodule.json`.
struct PackageBuilder: Equatable {
    /// Where `build` writes, in the package: the bundle as `<id>/` for `run`, and the archive.
    static let outputDirectory = ".build/flow-module"
    static let manifestName = "flowmodule.json"

    var packagePath: URL
    /// The dynamic library product; `nil` for the package's only one.
    var product: String?
    var contents = BundleContents()

    private var swiftArguments: [String] {
        ["--package-path", packagePath.path, "--configuration", "release", "--arch", "arm64"]
    }

    /// Builds and packs into `output`, or `.build/flow-module/<id>-<version>.flowmodule`; returns the bundle, left in
    /// `.build/flow-module/<id>/`, and the archive.
    func build(output: URL?, host: HostSupport = .flow) throws(ToolError) -> (bundle: ModuleBundle, archive: URL) {
        let manifestURL = packagePath.appending(path: Self.manifestName)
        // Before the build, which takes longer than a bad manifest needs to fail.
        let manifest = try ModulePacker.readManifest(manifestURL)
        let product: String = if let chosen = self.product {
            chosen
        } else {
            try Self.dynamicLibrary(in: Tool.run("swift", ["package", "dump-package", "--package-path", packagePath.path]))
        }
        try Tool.run("swift", ["build"] + swiftArguments + ["--product", product], showsOutput: true)
        let binPath = try Tool.run("swift", ["build"] + swiftArguments + ["--show-bin-path"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let binary = URL(filePath: binPath, directoryHint: .isDirectory).appending(path: "lib\(product).dylib")
        guard FileManager.default.fileExists(atPath: binary.path) else {
            throw ToolError("no \(binary.lastPathComponent) in \(binPath): is \(product) a dynamic library product?")
        }

        let directory = packagePath.appending(path: Self.outputDirectory, directoryHint: .isDirectory)
        let packer = ModulePacker(binary: binary, manifest: manifestURL, contents: contents)
        let bundle = try packer.makeBundle(at: directory.appending(path: manifest.id, directoryHint: .isDirectory), host: host)
        let archive = output ?? ModulePacker.archiveURL(for: bundle.manifest, in: directory)
        try ModuleArchive.create(from: bundle.url, at: archive)
        return (bundle, archive)
    }

    /// The name of the only dynamic library product in `swift package dump-package`'s JSON.
    static func dynamicLibrary(in dumpedPackage: String) throws(ToolError) -> String {
        let object = try? JSONSerialization.jsonObject(with: Data(dumpedPackage.utf8)) as? [String: Any]
        guard let products = object?["products"] as? [[String: Any]] else { throw ToolError("cannot read the package's products") }
        let names = products.compactMap { product -> String? in
            guard let type = product["type"] as? [String: Any], let library = type["library"] as? [String], library == ["dynamic"] else {
                return nil
            }
            return product["name"] as? String
        }
        guard names.count == 1, let name = names.first else {
            throw ToolError(names.isEmpty ? "the package has no dynamic library product" : "choose a product with --product: \(names.joined(separator: ", "))")
        }
        return name
    }
}
