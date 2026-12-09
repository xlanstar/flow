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
    /// `.build/flow-module/<id>/`, and the archive. The `.metallib` files of the product's targets' resource bundles,
    /// such as `FlowModuleShaders`', go into `Contents/Resources/`.
    func build(output: URL?, host: HostSupport = .flow) throws(ToolError) -> (bundle: ModuleBundle, archive: URL) {
        let manifestURL = packagePath.appending(path: Self.manifestName)
        // Before the build, which takes longer than a bad manifest needs to fail.
        let manifest = try ModulePacker.readManifest(manifestURL)
        let package = try DumpedPackage(json: Tool.run("swift", ["package", "dump-package", "--package-path", packagePath.path]))
        let product: String = if let chosen = self.product { chosen } else { try package.dynamicLibrary() }
        try Tool.run("swift", ["build"] + swiftArguments + ["--product", product], showsOutput: true)
        let binPath = try Tool.run("swift", ["build"] + swiftArguments + ["--show-bin-path"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let products = URL(filePath: binPath, directoryHint: .isDirectory)
        let binary = products.appending(path: "lib\(product).dylib")
        guard FileManager.default.fileExists(atPath: binary.path) else {
            throw ToolError("no \(binary.lastPathComponent) in \(binPath): is \(product) a dynamic library product?")
        }

        let directory = packagePath.appending(path: Self.outputDirectory, directoryHint: .isDirectory)
        var contents = contents
        contents.metalLibraries += package.metalLibraries(of: product, in: products)
        let packer = ModulePacker(binary: binary, manifest: manifestURL, contents: contents)
        let bundle = try packer.makeBundle(at: directory.appending(path: manifest.id, directoryHint: .isDirectory), host: host)
        let archive = output ?? ModulePacker.archiveURL(for: bundle.manifest, in: directory)
        try ModuleArchive.create(from: bundle.url, at: archive)
        return (bundle, archive)
    }
}

/// What `build` reads of `swift package dump-package`'s JSON.
struct DumpedPackage: Equatable {
    struct Product: Equatable {
        var name: String
        var isDynamicLibrary: Bool
        var targets: [String]
    }

    var name: String
    var products: [Product]

    init(json: String) throws(ToolError) {
        let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        guard let name = object?["name"] as? String, let products = object?["products"] as? [[String: Any]] else {
            throw ToolError("cannot read the package's products")
        }
        self.name = name
        self.products = products.compactMap { product in
            guard let name = product["name"] as? String else { return nil }
            let library = (product["type"] as? [String: Any])?["library"] as? [String]
            return Product(name: name, isDynamicLibrary: library == ["dynamic"], targets: product["targets"] as? [String] ?? [])
        }
    }

    /// The name of the only dynamic library product.
    func dynamicLibrary() throws(ToolError) -> String {
        let names = products.filter(\.isDynamicLibrary).map(\.name)
        guard names.count == 1, let name = names.first else {
            throw ToolError(names.isEmpty ? "the package has no dynamic library product" : "choose a product with --product: \(names.joined(separator: ", "))")
        }
        return name
    }

    /// The `.metallib` files SwiftPM put in the resource bundles (`<package>_<target>.bundle`, flat or with
    /// `Contents/Resources/`) of `product`'s targets in `products`, the build's bin path.
    func metalLibraries(of product: String, in products: URL) -> [URL] {
        let targets = self.products.first { $0.name == product }?.targets ?? []
        return targets.flatMap { target -> [URL] in
            let bundle = products.appending(path: "\(name)_\(target).bundle", directoryHint: .isDirectory)
            let items = FileManager.default.enumerator(at: bundle, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
            return items.filter { $0.pathExtension == "metallib" }.sorted { $0.path < $1.path }
        }
    }
}
