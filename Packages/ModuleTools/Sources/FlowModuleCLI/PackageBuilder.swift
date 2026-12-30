import FlowModuleFormat
import Foundation

/// `flow-module build`: builds a project's dynamic library for arm64 in release, with SwiftPM, Cargo, or CMake by the
/// file at its root, and packs it with the project's `flowmodule.json`.
struct PackageBuilder: Equatable {
    /// Where `build` writes, in the project: the bundle as `<id>/` for `run`, and the archive.
    static let outputDirectory = ".build/flow-module"
    static let manifestName = "flowmodule.json"

    enum BuildSystem: Equatable {
        case swiftPM, cargo, cmake

        /// By the first of `Package.swift`, `Cargo.toml`, and `CMakeLists.txt` in `directory`.
        init(of directory: URL) throws(ToolError) {
            let files: [(String, Self)] = [("Package.swift", .swiftPM), ("Cargo.toml", .cargo), ("CMakeLists.txt", .cmake)]
            guard let found = files.first(where: { FileManager.default.fileExists(atPath: directory.appending(path: $0.0).path) }) else {
                throw ToolError("no Package.swift, Cargo.toml, or CMakeLists.txt in \(directory.path)")
            }
            self = found.1
        }
    }

    var packagePath: URL
    /// The dynamic library: a SwiftPM product, a Rust library, or a CMake target; `nil` for the project's only one.
    var product: String?
    var contents = BundleContents()

    private var swiftArguments: [String] {
        ["--package-path", packagePath.path, "--configuration", "release", "--arch", "arm64"]
    }

    private var output: URL {
        packagePath.appending(path: Self.outputDirectory, directoryHint: .isDirectory)
    }

    /// Builds and packs into `output`, or else `.build/flow-module/<id>-<version>.flowmodule`, removing those of other
    /// versions there; returns the bundle, left in `.build/flow-module/<id>/`, and the archive. Into `Contents/Resources/`
    /// go the resources of the SwiftPM product's targets, `FlowMetalLibrary`'s metallib among them, or else the project's
    /// `Shaders/*.metal` compiled into `<library>.metallib`; and the project's LICENSE.
    /// The bundle's binary has no local symbols; `writeSymbols` keeps them.
    func build(output: URL?, host: HostSupport = .flow) throws(ToolError) -> (bundle: ModuleBundle, archive: URL) {
        let manifestURL = packagePath.appending(path: Self.manifestName)
        // Before the build, which takes longer than a bad manifest needs to fail.
        let manifest = try ModulePacker.readManifest(manifestURL)
        try ModulePacker.check(manifest, for: host)
        var contents = contents
        contents.licenses += LicenseFile.files(in: packagePath)
        let binary: URL
        switch try BuildSystem(of: packagePath) {
        case .swiftPM:
            let built = try buildSwiftPM()
            binary = built.binary
            if let warning = Self.sdkAliasWarning(binary: binary, id: manifest.id) { Tool.warn(warning) }
            contents.resourceItems += built.resources
        case .cargo:
            binary = try buildCargo(version: manifest.version.description)
            contents.resourceItems += try compileShaders(binary)
        case .cmake:
            binary = try buildCMake()
            contents.resourceItems += try compileShaders(binary)
        }

        try writeSymbols(of: binary, manifest: manifest)
        let packer = ModulePacker(binary: binary, manifest: manifestURL, contents: contents, stripsLocalSymbols: true)
        let bundle = try packer.makeBundle(at: self.output.appending(path: manifest.id, directoryHint: .isDirectory), host: host)
        let archive = output ?? Self.archiveURL(for: bundle.manifest, in: packagePath)
        if output == nil { removeArchives(of: manifest.id) }
        try ModuleArchive.create(from: bundle.url, at: archive)
        return (bundle, archive)
    }

    /// Where `build` writes the archive of `manifest` for the project at `directory`.
    static func archiveURL(for manifest: ModuleManifest, in directory: URL) -> URL {
        ModulePacker.archiveURL(for: manifest, in: directory.appending(path: outputDirectory, directoryHint: .isDirectory))
    }

    /// Keeps the symbols `build` strips as `.build/flow-module/<id>-<version>.dSYM`, by which a crash report of that build is
    /// symbolicated; those of other versions stay. Without debug information, it has the names of functions only.
    private func writeSymbols(of binary: URL, manifest: ModuleManifest) throws(ToolError) {
        let symbols = output.appending(path: "\(manifest.id)-\(manifest.version).dSYM", directoryHint: .isDirectory)
        do {
            try? FileManager.default.removeItem(at: symbols)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        } catch {
            throw ToolError("cannot write \(symbols.path): \(error.localizedDescription)")
        }
        try Tool.run("/usr/bin/dsymutil", [binary.path, "-o", symbols.path])
    }

    /// What to add when `binary` has FlowModuleSDK's classes under the SDK's own name, as a project from before `init`
    /// wrote the alias does: each Swift module that has them in Flow makes the ObjC runtime find two of each.
    static func sdkAliasWarning(binary: URL, id: String) -> String? {
        guard let data = try? Data(contentsOf: binary, options: .mappedIfSafe), data.range(of: Data("_TtC13FlowModuleSDK".utf8)) != nil
        else { return nil }
        return """
        \(binary.lastPathComponent) has FlowModuleSDK's classes under the SDK's own name, as other Swift modules in Flow may; \
        in Package.swift, add moduleAliases: ["FlowModuleSDK": "\(ModuleTemplate.sdkAlias(id: id))"] to the FlowModuleSDK product
        """
    }

    /// `<id>-<version>.flowmodule` files in `.build/flow-module/`, which `verify` and `test` would otherwise not tell apart.
    private func removeArchives(of id: String) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: output.path)) ?? []
        for name in names where name.hasPrefix("\(id)-") && name.hasSuffix(".flowmodule") {
            guard SemanticVersion(String(name.dropFirst(id.count + 1).dropLast(".flowmodule".count))) != nil else { continue }
            try? FileManager.default.removeItem(at: output.appending(path: name))
        }
    }

    private func buildSwiftPM() throws(ToolError) -> (binary: URL, resources: [URL]) {
        // At once, each 0.2–0.7 s: neither resolves dependencies nor locks `.build`, which `swift build` would wait for.
        let outputs = try Tool.runConcurrently([
            ("swift", ["package", "dump-package", "--package-path", packagePath.path]),
            ("swift", ["build"] + swiftArguments + ["--show-bin-path"]),
        ])
        let package = try DumpedPackage(json: outputs[0])
        let product: String = if let chosen = self.product { chosen } else { try package.dynamicLibrary() }
        try Tool.run("swift", ["build"] + swiftArguments + ["--product", product], showsOutput: true, failure: "swift build failed")
        let binPath = outputs[1].trimmingCharacters(in: .whitespacesAndNewlines)
        let products = URL(filePath: binPath, directoryHint: .isDirectory)
        let binary = products.appending(path: "lib\(product).dylib")
        guard FileManager.default.fileExists(atPath: binary.path) else {
            throw ToolError("no \(binary.lastPathComponent) in \(binPath): is \(product) a dynamic library product?")
        }
        return (binary, package.resources(of: product, in: products))
    }

    /// `cargo build --lib` of the workspace's default members; fails unless the library's package has the manifest's
    /// `version`.
    private func buildCargo(version: String) throws(ToolError) -> URL {
        let manifest = packagePath.appending(path: "Cargo.toml").path
        let metadata = try CargoMetadata(json: Tool.run("cargo", ["metadata", "--format-version", "1", "--no-deps", "--manifest-path", manifest]))
        let library: String = if let chosen = product { chosen } else { try metadata.dynamicLibrary() }
        if let cargoVersion = metadata.versions[library], cargoVersion != version {
            throw ToolError("Cargo.toml has version \(cargoVersion), \(Self.manifestName) \(version): make them the same")
        }
        try Tool.run(
            "cargo", ["build", "--lib", "--release", "--target", "aarch64-apple-darwin", "--manifest-path", manifest],
            showsOutput: true, failure: "cargo build failed"
        )
        let binary = metadata.targetDirectory.appending(path: "aarch64-apple-darwin/release/lib\(library).dylib")
        guard FileManager.default.fileExists(atPath: binary.path) else {
            throw ToolError("no \(binary.lastPathComponent) in \(binary.deletingLastPathComponent().path): is \(library) a cdylib?")
        }
        return binary
    }

    /// Configures `.build/cmake/` with the libraries in `.build/cmake/flow-module/`, and builds the target or all.
    private func buildCMake() throws(ToolError) -> URL {
        let build = packagePath.appending(path: ".build/cmake", directoryHint: .isDirectory)
        let libraries = build.appending(path: "flow-module", directoryHint: .isDirectory)
        try Tool.run("cmake", [
            "-S", packagePath.path, "-B", build.path, "-DCMAKE_BUILD_TYPE=Release", "-DCMAKE_OSX_ARCHITECTURES=arm64",
            "-DCMAKE_LIBRARY_OUTPUT_DIRECTORY_RELEASE=\(libraries.path)",
        ], showsOutput: true, failure: "cmake could not configure the project")
        try Tool.run(
            "cmake", ["--build", build.path, "--config", "Release"] + (product.map { ["--target", $0] } ?? []),
            showsOutput: true, failure: "cmake --build failed"
        )
        let names = (try? FileManager.default.contentsOfDirectory(atPath: libraries.path)) ?? []
        let dylibs = names.filter { name in
            let url = libraries.appending(path: name)
            return url.pathExtension == "dylib" && (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false
        }
        if let product {
            let name = "lib\(product).dylib"
            guard names.contains(name) else { throw ToolError("no \(name) in \(libraries.path): is \(product) a SHARED library?") }
            return libraries.appending(path: name)
        }
        guard dylibs.count == 1, let name = dylibs.first else {
            throw ToolError(dylibs
                .isEmpty ? "the project builds no SHARED library" : "choose a target with --product: \(dylibs.sorted().joined(separator: ", "))")
        }
        return libraries.appending(path: name)
    }

    /// The project's `Shaders/*.metal` compiled into `.build/flow-module/<library>.metallib`, with `Shaders/Include` and
    /// the Shader ABI headers on the include path, as `FlowMetalLibrary` does; none without shaders.
    private func compileShaders(_ binary: URL) throws(ToolError) -> [URL] {
        let shaders = packagePath.appending(path: "Shaders", directoryHint: .isDirectory)
        let sources = ((try? FileManager.default.contentsOfDirectory(atPath: shaders.path)) ?? [])
            .filter { $0.hasSuffix(".metal") }.sorted().map { shaders.appending(path: $0).path }
        guard !sources.isEmpty else { return [] }
        let name = binary.deletingPathExtension().lastPathComponent.replacing(/^lib/, with: "")
        let library = output.appending(path: "\(name).metallib")
        let include = FileManager.default.temporaryDirectory.appending(path: "flow-module-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: include) }
        do {
            for file in SDKFiles.shaderInclude {
                let url = include.appending(path: file.path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try file.contents.write(to: url, atomically: true, encoding: .utf8)
            }
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        } catch {
            throw ToolError("cannot write the Shader ABI headers: \(error.localizedDescription)")
        }
        try Self.checkMetalToolchain()
        let includes = ["-I", shaders.appending(path: "Include").path, "-I", include.path]
        try Tool.run(
            "/usr/bin/xcrun", ["metal", "-std=metal4.0"] + includes + ["-o", library.path] + sources,
            showsOutput: true, failure: "compiling Shaders/*.metal failed"
        )
        return [library]
    }

    /// Without Xcode's Metal Toolchain, xcrun's own error names no fix; as `FlowMetalLibrary` says.
    static func checkMetalToolchain(xcrun: String = "/usr/bin/xcrun") throws(ToolError) {
        do {
            try Tool.run(xcrun, ["-f", "metal"])
        } catch {
            throw ToolError("Display Graph shaders need Xcode's Metal Toolchain: xcodebuild -downloadComponent MetalToolchain")
        }
    }
}

/// What `build` reads of `cargo metadata`'s JSON.
struct CargoMetadata: Equatable {
    var targetDirectory: URL
    /// The `cdylib` libraries of the workspace's members.
    var dynamicLibraries: [String] = []
    /// The version of each library's package.
    var versions: [String: String] = [:]

    init(json: String) throws(ToolError) {
        let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        guard let directory = object?["target_directory"] as? String, let packages = object?["packages"] as? [[String: Any]] else {
            throw ToolError("cannot read the Cargo metadata")
        }
        targetDirectory = URL(filePath: directory, directoryHint: .isDirectory)
        for package in packages {
            for target in package["targets"] as? [[String: Any]] ?? [] {
                guard (target["kind"] as? [String])?.contains("cdylib") == true, let name = target["name"] as? String else { continue }
                dynamicLibraries.append(name)
                versions[name] = package["version"] as? String
            }
        }
    }

    /// The name of the only `cdylib`.
    func dynamicLibrary() throws(ToolError) -> String {
        guard dynamicLibraries.count == 1, let name = dynamicLibraries.first else {
            let names = dynamicLibraries.joined(separator: ", ")
            throw ToolError(dynamicLibraries.isEmpty ? "the workspace has no cdylib library" : "choose a library with --product: \(names)")
        }
        return name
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

    /// The files and folders SwiftPM put in the resource bundles of `product`'s targets in `products`, the build's bin
    /// path: `<package>_<target>.bundle`, flat or with `Contents/Resources/`, as `Bundle.module` finds them in tests.
    func resources(of product: String, in products: URL) -> [URL] {
        let targets = self.products.first { $0.name == product }?.targets ?? []
        return targets.flatMap { target -> [URL] in
            let bundle = products.appending(path: "\(name)_\(target).bundle", directoryHint: .isDirectory)
            let list = { (directory: URL) in try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) }
            // SwiftPM writes the bundle's own Info.plist, and refuses a resource of that name.
            return (list(bundle.appending(path: "Contents/Resources")) ?? list(bundle) ?? [])
                .filter { $0.lastPathComponent != "Info.plist" }.sorted { $0.path < $1.path }
        }
    }
}
