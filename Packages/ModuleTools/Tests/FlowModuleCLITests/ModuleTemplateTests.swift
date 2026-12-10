@testable import FlowModuleCLI
import FlowModuleFormat
import Foundation
import Testing

/// Whether `tool` is in PATH: machines without Rust or CMake skip those templates.
private func installed(_ tool: String) -> Bool {
    (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").contains { FileManager.default.isExecutableFile(atPath: "\($0)/\(tool)") }
}

struct ModuleTemplateTests {
    @Test(arguments: [
        ("my-av1", "MyAv1", "my_av1"), ("av1", "Av1", "av1"), ("Already Named", "AlreadyNamed", "already_named"), ("2d", "Module2d", "module_2d"),
        ("déjà", "DJ", "d_j"),
    ])
    func namesTheTargetAfterTheDirectory(directory: String, target: String, crate: String) {
        let template = ModuleTemplate(directory: URL(filePath: "/tmp/\(directory)", directoryHint: .isDirectory), language: .swift, id: "a.b")
        #expect(template.targetName == target)
        #expect(template.crateName == crate)
    }

    /// Each template in SDK/, embedded, with the names of `init` in place of the template's.
    @Test(arguments: [
        (ModuleTemplate.Language.swift, ["Package.swift", "Sources/HelloAv1/HelloAv1.swift", "Tests/HelloAv1Tests/HelloAv1Tests.swift"]),
        (.c, ["Package.swift", "Sources/HelloAv1/HelloAv1.c"]),
        (.rust, ["Cargo.toml", "src/lib.rs"]),
        (.cpp, ["CMakeLists.txt", "Sources/HelloAv1.cpp", "Tests/HelloAv1Tests.cpp"]),
    ])
    func replacesTheTemplatesNames(language: ModuleTemplate.Language, sources: [String]) throws {
        let template = ModuleTemplate(directory: URL(filePath: "/tmp/hello-av1", directoryHint: .isDirectory), language: language, id: "com.example.av1")
        let files = try template.files()
        #expect(files.map(\.path).sorted() == ([".gitignore", "flowmodule.json"] + sources).sorted())
        for file in files {
            for name in ["MyModule", "my_module", "com.example.mymodule"] {
                #expect(!file.path.contains(name) && !file.contents.contains(name), "\(file.path) has \(name)")
            }
        }
        if language == .rust {
            #expect(try #require(files.first { $0.path == "Cargo.toml" }).contents.contains(#"name = "hello_av1""#))
        }
    }

    @Test func namesTheProjectAsItsLanguageDoes() {
        let directory = URL(filePath: "/tmp/hello-av1", directoryHint: .isDirectory)
        #expect(ModuleTemplate(directory: directory, language: .rust, id: "a.b").projectName == "hello_av1")
        #expect(ModuleTemplate(directory: directory, language: .cpp, id: "a.b").projectName == "HelloAv1")
    }

    /// An id may hold the template's names, which `init` replaces first.
    @Test func keepsAnIDWithTheTemplatesName() throws {
        let template = ModuleTemplate(directory: URL(filePath: "/tmp/hello-av1", directoryHint: .isDirectory), language: .swift, id: "com.example.MyModule")
        let tests = try #require(template.files().first { $0.path == "Tests/HelloAv1Tests/HelloAv1Tests.swift" })
        #expect(tests.contents.contains(#"TestHost(moduleID: "com.example.MyModule""#))
    }

    @Test func writesAManifestFlowReads() throws {
        let directory = try TemporaryDirectory()
        let template = ModuleTemplate(directory: directory.url("av1"), language: .c, id: "com.example.av1", name: #"The "AV1" / Decoder"#)
        try template.write()
        let manifest = try ModuleManifest(json: Data(contentsOf: directory.url("av1/flowmodule.json")))
        #expect(manifest.id == "com.example.av1")
        #expect(manifest.name == #"The "AV1" / Decoder"#)
        #expect(manifest.version.description == "0.1.0")
        #expect(manifest.abi == 0)
    }

    @Test(arguments: [("av1", "invalid module id av1"), ("dev.lanstar.flow.av1", "module id dev.lanstar.flow.av1 uses the reserved prefix dev.lanstar.flow.")])
    func rejectsAnID(id: String, message: String) {
        let template = ModuleTemplate(directory: URL(filePath: "/tmp/av1", directoryHint: .isDirectory), language: .swift, id: id)
        #expect(throws: ToolError(message)) { try template.files() }
    }

    @Test func replacesNoFile() throws {
        let directory = try TemporaryDirectory()
        try directory.write("// mine", to: "av1/Package.swift")
        let template = ModuleTemplate(directory: directory.url("av1"), language: .swift, id: "com.example.av1")
        #expect(throws: ToolError("Package.swift already exists in \(directory.url("av1").path)")) { try template.write() }
        #expect(!FileManager.default.fileExists(atPath: directory.url("av1/flowmodule.json").path))
        #expect(try String(contentsOf: directory.url("av1/Package.swift"), encoding: .utf8) == "// mine")
    }

    /// `init`, `build`, and `verify` end to end, against this checkout's SDK; the Swift template's own tests pass.
    @Test(arguments: [ModuleTemplate.Language.swift, .c])
    func buildsASwiftPMModuleThatVerifies(language: ModuleTemplate.Language) throws {
        let directory = try TemporaryDirectory()
        let template = try writeTemplate(language, in: directory)
        try expectBuild(template, binary: "libHelloAv1.dylib", in: directory)
        if language == .swift {
            try run("/usr/bin/env", ["swift", "test", "--package-path", template.directory.path])
        }
    }

    /// The Rust template, with shaders at the root that `build` compiles with the Shader ABI headers; its tests pass.
    @Test(.enabled(if: installed("cargo"))) func buildsACargoModuleThatVerifies() throws {
        let directory = try TemporaryDirectory()
        let template = try writeTemplate(.rust, in: directory)
        try writeShaders(to: "hello-av1/Shaders", in: directory)
        let archive = try expectBuild(template, binary: "libhello_av1.dylib", in: directory)
        #expect(try ModuleArchive.entries(of: archive).map(\.name).contains("Contents/Resources/hello_av1.metallib"))
        try run("/usr/bin/env", ["cargo", "test", "--manifest-path", directory.url("hello-av1/Cargo.toml").path])
    }

    /// The C++ template, built by CMake with the SDK's header; its tests pass under ctest.
    @Test(.enabled(if: installed("cmake"))) func buildsACMakeModuleThatVerifies() throws {
        let directory = try TemporaryDirectory()
        let template = try writeTemplate(.cpp, in: directory)
        try expectBuild(template, binary: "libHelloAv1.dylib", in: directory)
        try run("/usr/bin/env", ["ctest", "--test-dir", directory.url("hello-av1/.build/cmake").path, "--output-on-failure"])
    }

    /// `FlowMetalLibrary` compiles the target's `Shaders/` once for both: `build` packs the metallib, and the tests find
    /// it in the target's resource bundle, as docs/module-sdk.md#display-graph-節點 tells authors.
    @Test func buildsShadersIntoTheModule() throws {
        let directory = try TemporaryDirectory()
        let template = try writeTemplate(.swift, in: directory)
        let packageFile = directory.url("hello-av1/Package.swift")
        let sdk = #"dependencies: [.product(name: "FlowModuleSDK", package: "flow-module-sdk")]"#
        let package = try String(contentsOf: packageFile, encoding: .utf8)
        #expect(package.contains(sdk))
        let plugin = #", exclude: ["Shaders"], plugins: [.plugin(name: "FlowMetalLibrary", package: "flow-module-sdk")]"#
        try package.replacingOccurrences(of: sdk, with: sdk + plugin).write(to: packageFile, atomically: true, encoding: .utf8)
        try writeShaders(to: "hello-av1/Sources/HelloAv1/Shaders", in: directory)
        try directory.write("""
        import Foundation
        @testable import HelloAv1
        import Testing

        // No GPU: CI's virtual machines have no Metal 4.
        @Test func findsTheLibrary() throws {
            let resources = try #require(Bundle.module.resourceURL)
            let library = try Data(contentsOf: resources.appending(path: "HelloAv1.metallib"))
            #expect(library.prefix(4) == Data("MTLB".utf8))
        }

        """, to: "hello-av1/Tests/HelloAv1Tests/ShaderTests.swift")

        let (_, archive) = try PackageBuilder(packagePath: template.directory).build(output: nil)
        let names = try ModuleArchive.entries(of: archive).map(\.name)
        #expect(names.contains("Contents/Resources/HelloAv1.metallib"))
        _ = try ModuleVerifier.verify(archive)
        try run("/usr/bin/env", ["swift", "test", "--package-path", template.directory.path, "--filter", "findsTheLibrary"])
    }

    @Test func refusesADirectoryWithoutAProject() throws {
        let directory = try TemporaryDirectory()
        try directory.writeManifest()
        #expect(throws: ToolError("no Package.swift, Cargo.toml, or CMakeLists.txt in \(directory.url.path)")) {
            try PackageBuilder(packagePath: directory.url).build(output: nil)
        }
    }

    /// Builds, packs, and verifies `template`, whose binary is `binary`; returns the archive.
    @discardableResult
    private func expectBuild(_ template: ModuleTemplate, binary: String, in directory: TemporaryDirectory) throws -> URL {
        let (bundle, archive) = try PackageBuilder(packagePath: template.directory).build(output: nil)
        #expect(archive == directory.url("hello-av1/.build/flow-module/com.example.template-0.1.0.flowmodule"))
        #expect(bundle.url == directory.url("hello-av1/.build/flow-module/com.example.template").standardizedFileURL)
        #expect(bundle.binary.lastPathComponent == binary)
        #expect(try ModuleVerifier.verify(archive).name == "hello-av1")
        return archive
    }

    /// A shader that includes the Shader ABI and a header of its own `Shaders/Include/`.
    private func writeShaders(to path: String, in directory: TemporaryDirectory) throws {
        try directory.write("#define INVERT(color) (1 - (color))\n", to: "\(path)/Include/Invert.h")
        try directory.write("""
        #include "Flow/ShaderABI.h"
        #include "Invert.h"

        kernel void invert(metal::texture2d<float, metal::access::read_write> picture [[texture(0)]], uint2 position [[thread_position_in_grid]]) {
            picture.write(INVERT(picture.read(position)), position);
        }

        """, to: "\(path)/Invert.metal")
    }

    /// The template in `directory/hello-av1`, depending on this checkout's SDK: its release is not reachable from tests.
    private func writeTemplate(_ language: ModuleTemplate.Language, in directory: TemporaryDirectory) throws -> ModuleTemplate {
        try copySDK(to: directory.url("flow-module-sdk"))
        let template = ModuleTemplate(directory: directory.url("hello-av1"), language: language, id: "com.example.template")
        try template.write()
        let version = ModuleTemplate.sdkVersion
        let (file, dependency, local) = switch language {
        case .swift, .c:
            ("Package.swift", #".package(url: "https://github.com/xlanstar/flow-module-sdk", from: "\#(version)")"#, #".package(path: "../flow-module-sdk")"#)
        case .cpp:
            (
                "CMakeLists.txt",
                "GIT_REPOSITORY https://github.com/xlanstar/flow-module-sdk GIT_TAG \(version) GIT_SHALLOW TRUE",
                "SOURCE_DIR ${CMAKE_CURRENT_LIST_DIR}/../flow-module-sdk"
            )
        case .rust:
            try ("Cargo.toml", rustDependency(in: directory.url("hello-av1/Cargo.toml")), #"flow-module = { path = "\#(Self.rustSDK.path)" }"#)
        }
        let url = directory.url("hello-av1/\(file)")
        let contents = try String(contentsOf: url, encoding: .utf8)
        #expect(contents.contains(dependency))
        try contents.replacingOccurrences(of: dependency, with: local).write(to: url, atomically: true, encoding: .utf8)
        return template
    }

    /// SDK/rust/flow-module, the crate the Rust template depends on.
    private static let rustSDK = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../../SDK/rust/flow-module").standardizedFileURL

    /// The line of `manifest` that depends on the Rust SDK's release.
    private func rustDependency(in manifest: URL) throws -> String {
        try #require(String(contentsOf: manifest, encoding: .utf8).split(separator: "\n").first { $0.hasPrefix("flow-module = ") }.map(String.init))
    }

    /// The parts of Packages/ModuleSDK SwiftPM reads, as the `flow-module-sdk` package the templates name.
    private func copySDK(to destination: URL) throws {
        let sdk = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../ModuleSDK").standardizedFileURL
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        for item in ["Package.swift", "Sources", "Plugins", "Shaders"] {
            try FileManager.default.copyItem(at: sdk.appending(path: item), to: destination.appending(path: item))
        }
    }
}
