@testable import FlowModuleCLI
import CryptoKit
import FlowModuleFormat
import Foundation
import Testing

struct ModulePackerTests {
    @Test func packsAModuleThatVerifies() throws {
        let directory = try TemporaryDirectory()
        let binary = try directory.compile(moduleSource(), to: "build/Packed.dylib")
        let packer = try ModulePacker(binary: binary, manifest: directory.writeManifest())

        let (bundle, archive) = try packer.pack(to: nil, defaultDirectory: directory.url)
        #expect(archive == directory.url("com.example.packed-1.2.3.flowmodule"))
        #expect(bundle.manifest.version.description == "1.2.3")
        let names = try ModuleArchive.entries(of: archive).map(\.name).filter { !$0.hasSuffix("/") }
        #expect(Set(names) == ["Contents/flowmodule.json", "Contents/MacOS/Packed.dylib"])
        #expect(try ModuleVerifier.verify(archive).id == "com.example.packed")
    }

    /// The copy is signed again: a build step after linking (here removing the signature) leaves none.
    @Test func signsTheBinaryAdHoc() throws {
        let directory = try TemporaryDirectory()
        let binary = try directory.compile(moduleSource(), to: "Packed.dylib")
        try run("/usr/bin/codesign", ["--remove-signature", binary.path])
        let packer = try ModulePacker(binary: binary, manifest: directory.writeManifest())
        let bundle = try packer.makeBundle(at: directory.url("bundle"))
        try run("/usr/bin/codesign", ["--verify", "--strict", bundle.binary.path])
    }

    /// `pack` leaves the binary's symbols, as it may be a debug build; `build` strips only the copy.
    @Test func stripsOnlyTheCopyOfABuild() throws {
        let directory = try TemporaryDirectory()
        let source = moduleSource(calling: "helper") + "\n__attribute__((noinline, visibility(\"hidden\"))) int helper(void) { return 0; }"
        let binary = try directory.compile(source, to: "Packed.dylib", arguments: ["-g"])
        var packer = try ModulePacker(binary: binary, manifest: directory.writeManifest())
        let bundle = try packer.makeBundle(at: directory.url("bundle"))
        #expect(try Symbols(of: bundle.binary).localFunctions == ["_helper"])
        packer.stripsLocalSymbols = true
        let stripped = try packer.makeBundle(at: directory.url("stripped"))
        #expect(try Symbols(of: stripped.binary).localFunctions.isEmpty)
        #expect(try Symbols(of: binary).localFunctions == ["_helper"])
    }

    @Test func copiesResourcesAndFrameworks() throws {
        let directory = try TemporaryDirectory()
        let helper = try directory.compile(
            "int helper(void) { return 0; }", to: "libHelper.dylib", arguments: ["-install_name", "@loader_path/../Frameworks/libHelper.dylib"]
        )
        let binary = try directory.compile(moduleSource(calling: "helper"), to: "Packed.dylib", arguments: [helper.path])
        try directory.write("strings", to: "Resources/en.lproj/Localizable.strings")
        let contents = BundleContents(resources: directory.url("Resources"), frameworks: [helper])
        let packer = try ModulePacker(binary: binary, manifest: directory.writeManifest(), contents: contents)

        let (_, archive) = try packer.pack(to: directory.url("out/a.flowmodule"), defaultDirectory: directory.url)
        let names = try ModuleArchive.entries(of: archive).map(\.name).filter { !$0.hasSuffix("/") }
        #expect(Set(names) == [
            "Contents/flowmodule.json", "Contents/MacOS/Packed.dylib", "Contents/Frameworks/libHelper.dylib",
            "Contents/Resources/en.lproj/Localizable.strings",
        ])
        _ = try ModuleVerifier.verify(archive)
    }

    @Test func verifiesABundleDirectory() throws {
        let directory = try TemporaryDirectory()
        let packer = try ModulePacker(binary: directory.compile(moduleSource(), to: "Packed.dylib"), manifest: directory.writeManifest())
        _ = try packer.makeBundle(at: directory.url("bundle"))
        #expect(try ModuleVerifier.verify(directory.url("bundle")).name == "Packed")
        #expect(throws: ToolError("no such file: \(directory.url("missing").path)")) { try ModuleVerifier.verify(directory.url("missing")) }
    }

    @Test func rejectsAModuleFlowWouldNotLoad() throws {
        let directory = try TemporaryDirectory()
        let binary = try directory.compile(moduleSource(), to: "Packed.dylib")
        let noEntry = try directory.compile(moduleSource(entry: false), to: "NoEntry.dylib")

        let missingID = try ModulePacker(binary: binary, manifest: directory.writeManifest(removing: ["id"], to: "a.json"))
        #expect(throws: ToolError("a.json lacks id")) { try missingID.pack(to: nil, defaultDirectory: directory.url) }
        let requires = try ModulePacker(binary: binary, manifest: directory.writeManifest(["requires": ["x-presenter", "media.sources"]], to: "b.json"))
        let supported = HostSupport.flow.capabilities.sorted().joined(separator: ", ")
        #expect(throws: ToolError("""
        missing capabilities: x-presenter, media.sources (did you mean media.source?); this flow-module supports \(supported) \
        and may be older than the module's SDK
        """)) {
            try requires.pack(to: nil, defaultDirectory: directory.url)
        }
        let entry = try ModulePacker(binary: noEntry, manifest: directory.writeManifest())
        #expect(throws: ToolError("the binary does not export flow_module_v0")) { try entry.pack(to: nil, defaultDirectory: directory.url) }
        let notDylib = try ModulePacker(binary: directory.write("", to: "Packed.so"), manifest: directory.writeManifest())
        #expect(throws: ToolError("Packed.so is not a .dylib")) { try notDylib.pack(to: nil, defaultDirectory: directory.url) }
        let sameName = try ModulePacker(binary: binary, manifest: directory.writeManifest(), contents: BundleContents(frameworks: [binary, binary]))
        #expect(throws: ToolError("two frameworks named Packed.dylib")) { try sameName.pack(to: nil, defaultDirectory: directory.url) }
        #expect(!FileManager.default.fileExists(atPath: directory.url("com.example.packed-1.2.3.flowmodule").path))
    }

    /// The value's form, and the file once.
    @Test(arguments: [
        (["version": "1.0"] as [String: any Sendable], "flowmodule.json has an invalid version: use SemVer, e.g. 1.2.0"),
        (["id": "Hello"], "flowmodule.json: invalid module id Hello: use reverse DNS, e.g. com.example.hello (letters, digits, and -, with dots)"),
    ])
    func describesABadManifest(fields: [String: any Sendable], message: String) throws {
        let directory = try TemporaryDirectory()
        let manifest = try directory.writeManifest(fields)
        #expect(throws: ToolError(message)) { try ModulePacker.readManifest(manifest) }
    }

    @Test func measuresEditDistance() {
        #expect(ModulePacker.editDistance("media.sources", "media.source") == 1)
        #expect(ModulePacker.editDistance("vidoe.decoder", "video.decoder") == 2)
        #expect(ModulePacker.editDistance("", "abc") == 3)
        #expect(ModulePacker.editDistance("x-presenter", "media.source") > 2)
    }

    /// `--output .` names a directory, which packing must not replace.
    @Test func keepsADirectoryGivenAsTheOutput() throws {
        let directory = try TemporaryDirectory()
        let packer = try ModulePacker(binary: directory.compile(moduleSource(), to: "Packed.dylib"), manifest: directory.writeManifest())
        #expect(throws: ToolError("\(directory.url.path) is a directory")) { try packer.pack(to: directory.url, defaultDirectory: directory.url) }
        #expect(FileManager.default.fileExists(atPath: directory.url("Packed.dylib").path))
    }

    /// `HostSupport.flow` is what `verify` checks against by default.
    @Test func checksForTheGivenHost() throws {
        let directory = try TemporaryDirectory()
        let packer = try ModulePacker(
            binary: directory.compile(moduleSource(), to: "Packed.dylib"), manifest: directory.writeManifest(["requires": ["x-presenter"]])
        )
        let host = HostSupport(abiMajors: 0...0, capabilities: ["x-presenter"])
        _ = try packer.makeBundle(at: directory.url("bundle"), host: host)
    }

    @Test func checksum() throws {
        let directory = try TemporaryDirectory()
        let file = try directory.write("abc", to: "a.flowmodule")
        #expect(try Checksum.sha256(of: file) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(throws: ToolError.self) { try Checksum.sha256(of: directory.url("missing")) }
    }

    /// Read in 1 MiB chunks.
    @Test func checksumOfALargeFile() throws {
        let directory = try TemporaryDirectory()
        let data = Data((0..<(3 << 20) + 1).map { UInt8(truncatingIfNeeded: $0 * 7) })
        let file = directory.url("large.flowmodule")
        try data.write(to: file)
        #expect(try Checksum.sha256(of: file) == SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }

    @Test func findsTheDynamicLibraryProduct() throws {
        let product = { (name: String, type: String) in #"{"name": "\#(name)", "type": {"library": ["\#(type)"]}}"# }
        let package = { (products: [String]) in try DumpedPackage(json: #"{"name": "P", "products": [\#(products.joined(separator: ","))]}"#) }
        #expect(try package([product("Static", "automatic"), product("AV1", "dynamic")]).dynamicLibrary() == "AV1")
        #expect(throws: ToolError("the package has no dynamic library product")) {
            try package([product("Static", "automatic")]).dynamicLibrary()
        }
        #expect(throws: ToolError("choose a product with --product: A, B")) {
            try package([product("A", "dynamic"), product("B", "dynamic")]).dynamicLibrary()
        }
    }

    @Test func findsTheCdylib() throws {
        let target = { (name: String, kind: String) in #"{"name": "\#(name)", "kind": ["\#(kind)"]}"# }
        let metadata = { (targets: [String]) in
            try CargoMetadata(json: #"""
            {"target_directory": "/w/target", "packages": [{"version": "1.0.0", "targets": [\#(targets.joined(separator: ","))]}]}
            """#)
        }
        let found = try metadata([target("tool", "bin"), target("av1", "cdylib")])
        #expect(found.targetDirectory.path == "/w/target")
        #expect(found.versions == ["av1": "1.0.0"])
        #expect(try found.dynamicLibrary() == "av1")
        #expect(throws: ToolError("the workspace has no cdylib library")) { try metadata([target("av1", "lib")]).dynamicLibrary() }
        #expect(throws: ToolError("choose a library with --product: a, b")) {
            try metadata([target("a", "cdylib"), target("b", "cdylib")]).dynamicLibrary()
        }
    }

    /// Both layouts SwiftPM's build systems give a resource bundle, without the bundle's own files; only the product's
    /// targets count.
    @Test func findsTheProductsResources() throws {
        let directory = try TemporaryDirectory()
        try directory.write("", to: "P_A.bundle/A.metallib")
        try directory.write("", to: "P_A.bundle/Info.plist")
        try directory.write("", to: "P_B.bundle/Contents/Info.plist")
        try directory.write("", to: "P_B.bundle/Contents/_CodeSignature/CodeResources")
        try directory.write("", to: "P_B.bundle/Contents/Resources/B.metallib")
        try directory.write("", to: "P_B.bundle/Contents/Resources/Models/B.weights")
        try directory.write("", to: "P_B.bundle/Contents/Resources/notes.txt")
        try directory.write("", to: "P_Other.bundle/Other.metallib")
        let package = try DumpedPackage(json: #"""
        {"name": "P", "products": [{"name": "M", "type": {"library": ["dynamic"]}, "targets": ["A", "B", "C"]}]}
        """#)
        #expect(package.resources(of: "M", in: directory.url).map(\.lastPathComponent) == ["A.metallib", "B.metallib", "Models", "notes.txt"])
    }

    @Test func copiesTheTargetsResources() throws {
        let directory = try TemporaryDirectory()
        let binary = try directory.compile(moduleSource(), to: "Packed.dylib")
        let library = try directory.write("MTLB", to: "P_A.bundle/A.metallib")
        try directory.write("weights", to: "P_A.bundle/Models/A.weights")
        try directory.write("strings", to: "Resources/Localizable.strings")
        let contents = BundleContents(resources: directory.url("Resources"), resourceItems: [library, directory.url("P_A.bundle/Models")])
        let bundle = try ModulePacker(binary: binary, manifest: directory.writeManifest(), contents: contents).makeBundle(at: directory.url("bundle"))
        let resources = try FileManager.default.contentsOfDirectory(atPath: bundle.url.appending(path: "Contents/Resources").path)
        #expect(Set(resources) == ["A.metallib", "Localizable.strings", "Models"])
        #expect(try Data(contentsOf: bundle.url.appending(path: "Contents/Resources/Models/A.weights")) == Data("weights".utf8))

        try directory.write("MTLB", to: "Resources/A.metallib")
        #expect(throws: ToolError("two resources named A.metallib")) {
            try ModulePacker(binary: binary, manifest: directory.writeManifest(), contents: contents).makeBundle(at: directory.url("bundle"))
        }
    }

    /// A project's LICENSE, here linked from its repository's root, as a file; not a folder of that name.
    @Test func copiesTheLicense() throws {
        let directory = try TemporaryDirectory()
        try directory.write("MIT", to: "LICENSE")
        try directory.write("", to: "project/LICENSE.md/notes")
        try FileManager.default.createSymbolicLink(atPath: directory.url("project/LICENSE").path, withDestinationPath: "../LICENSE")
        let licenses = LicenseFile.files(in: directory.url("project"))
        #expect(licenses.map(\.lastPathComponent) == ["LICENSE"])

        let binary = try directory.compile(moduleSource(), to: "Packed.dylib")
        let packer = try ModulePacker(binary: binary, manifest: directory.writeManifest(), contents: BundleContents(licenses: licenses))
        let bundle = try packer.makeBundle(at: directory.url("bundle"))
        #expect(try Data(contentsOf: bundle.url.appending(path: "Contents/Resources/LICENSE")) == Data("MIT".utf8))
    }

    @Test func warnsOfAModuleWithoutALicense() throws {
        let directory = try TemporaryDirectory()
        let packer = try ModulePacker(binary: directory.compile(moduleSource(), to: "Packed.dylib"), manifest: directory.writeManifest())
        let (_, archive) = try packer.pack(to: nil, defaultDirectory: directory.url)
        var warnings: [String] = []
        _ = try ModuleVerifier.verify(archive) { warnings.append($0) }
        let warning = """
        no LICENSE in Contents/Resources, whose notice most licenses require in every copy; \
        flow-module build copies the project's LICENSE, LICENSE.txt, or LICENSE.md
        """
        #expect(warnings == [warning])
        warnings = []
        let bundle = directory.url("bundle")
        _ = try packer.makeBundle(at: bundle)
        try directory.write("MIT", to: "bundle/Contents/Resources/LICENSE.txt")
        _ = try ModuleVerifier.verify(bundle) { warnings.append($0) }
        #expect(warnings.isEmpty)
    }

    @Test func opensANewFlowThatItWaitsFor() {
        let bundle = URL(filePath: "/tmp/m", directoryHint: .isDirectory)
        let module = FlowLauncher.Source.module(bundle)
        #expect(FlowLauncher(source: module).openArguments(bundle) == ["-n", "-W", "-b", "dev.lanstar.flow", "--args", "--module", "/tmp/m"])
        #expect(FlowLauncher(app: URL(filePath: "/A/Flow.app"), source: module).openArguments(bundle) == [
            "-n", "-W", "/A/Flow.app", "--args", "--module", "/tmp/m",
        ])
    }

    /// `install` hands the file to Flow as Finder would, so the running Flow confirms it.
    @Test func installOpensTheFileInFlow() {
        let module = URL(filePath: "/tmp/a.flowmodule")
        #expect(FlowInstallHandoff(module: .file(module)).openArguments(module) == ["-b", "dev.lanstar.flow", "/tmp/a.flowmodule"])
        #expect(FlowInstallHandoff(app: URL(filePath: "/A/Flow.app"), module: .file(module)).openArguments(module) == [
            "-a", "/A/Flow.app", "/tmp/a.flowmodule",
        ])
        #expect(throws: ToolError("not a .flowmodule file: /tmp")) { try FlowInstallHandoff(module: .file(URL(filePath: "/tmp"))).run() }
        #expect(throws: ToolError("no such file: /tmp/none.flowmodule")) {
            try FlowInstallHandoff(module: .file(URL(filePath: "/tmp/none.flowmodule"))).run()
        }
    }

    /// Without a file, `verify`, `test`, and `install` take what `build` wrote for the project's manifest.
    @Test func findsTheProjectsModule() throws {
        let directory = try TemporaryDirectory()
        let project = ModuleLocation.project(directory.url)
        #expect(throws: ToolError("give a module, or run this in a project: no flowmodule.json in \(directory.url.path)")) { try project.url() }
        try directory.writeManifest()
        #expect(throws: ToolError(
            "no .build/flow-module/com.example.packed-1.2.3.flowmodule in \(directory.url.path): build it first with flow-module build"
        )) { try project.url() }
        let archive = try directory.write("", to: ".build/flow-module/com.example.packed-1.2.3.flowmodule")
        #expect(try project.url() == archive)
    }
}
