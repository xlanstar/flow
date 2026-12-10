@testable import FlowModuleCLI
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
        #expect(throws: ToolError("a.json: flowmodule.json lacks id")) { try missingID.pack(to: nil, defaultDirectory: directory.url) }
        let requires = try ModulePacker(binary: binary, manifest: directory.writeManifest(["requires": ["x-presenter"]], to: "b.json"))
        let supported = HostSupport.flow.capabilities.sorted().joined(separator: ", ")
        #expect(throws: ToolError("missing capabilities: x-presenter; this flow-module supports \(supported)")) {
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
            try CargoMetadata(json: #"{"target_directory": "/w/target", "packages": [{"targets": [\#(targets.joined(separator: ","))]}]}"#)
        }
        let found = try metadata([target("tool", "bin"), target("av1", "cdylib")])
        #expect(found.targetDirectory.path == "/w/target")
        #expect(try found.dynamicLibrary() == "av1")
        #expect(throws: ToolError("the workspace has no cdylib library")) { try metadata([target("av1", "lib")]).dynamicLibrary() }
        #expect(throws: ToolError("choose a library with --product: a, b")) {
            try metadata([target("a", "cdylib"), target("b", "cdylib")]).dynamicLibrary()
        }
    }

    /// Both layouts SwiftPM's build systems give a resource bundle; only the product's targets count.
    @Test func findsTheProductsMetalLibraries() throws {
        let directory = try TemporaryDirectory()
        try directory.write("", to: "P_A.bundle/A.metallib")
        try directory.write("", to: "P_B.bundle/Contents/Resources/B.metallib")
        try directory.write("", to: "P_B.bundle/Contents/Resources/notes.txt")
        try directory.write("", to: "P_Other.bundle/Other.metallib")
        let package = try DumpedPackage(json: #"""
        {"name": "P", "products": [{"name": "M", "type": {"library": ["dynamic"]}, "targets": ["A", "B", "C"]}]}
        """#)
        #expect(package.metalLibraries(of: "M", in: directory.url).map(\.lastPathComponent) == ["A.metallib", "B.metallib"])
    }

    @Test func copiesMetalLibrariesIntoResources() throws {
        let directory = try TemporaryDirectory()
        let binary = try directory.compile(moduleSource(), to: "Packed.dylib")
        let library = try directory.write("MTLB", to: "P_A.bundle/A.metallib")
        try directory.write("strings", to: "Resources/Localizable.strings")
        let contents = BundleContents(resources: directory.url("Resources"), metalLibraries: [library])
        let bundle = try ModulePacker(binary: binary, manifest: directory.writeManifest(), contents: contents).makeBundle(at: directory.url("bundle"))
        let resources = try FileManager.default.contentsOfDirectory(atPath: bundle.url.appending(path: "Contents/Resources").path)
        #expect(Set(resources) == ["A.metallib", "Localizable.strings"])

        try directory.write("MTLB", to: "Resources/A.metallib")
        #expect(throws: ToolError("two resources named A.metallib")) {
            try ModulePacker(binary: binary, manifest: directory.writeManifest(), contents: contents).makeBundle(at: directory.url("bundle"))
        }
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
        #expect(FlowInstallHandoff(module: module).openArguments == ["-b", "dev.lanstar.flow", "/tmp/a.flowmodule"])
        #expect(FlowInstallHandoff(app: URL(filePath: "/A/Flow.app"), module: module).openArguments == ["-a", "/A/Flow.app", "/tmp/a.flowmodule"])
        #expect(throws: ToolError("not a .flowmodule file: /tmp")) { try FlowInstallHandoff(module: URL(filePath: "/tmp")).run() }
        #expect(throws: ToolError("no such file: /tmp/none.flowmodule")) { try FlowInstallHandoff(module: URL(filePath: "/tmp/none.flowmodule")).run() }
    }
}
