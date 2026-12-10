@testable import FlowModuleCLI
import FlowModuleFormat
import Foundation
import Testing

struct ModuleTemplateTests {
    @Test(arguments: [("my-av1", "MyAv1"), ("av1", "Av1"), ("Already Named", "AlreadyNamed"), ("2d", "Module2d"), ("déjà", "DJ")])
    func namesTheTargetAfterTheDirectory(directory: String, target: String) {
        let template = ModuleTemplate(directory: URL(filePath: "/tmp/\(directory)", directoryHint: .isDirectory), language: .swift, id: "a.b")
        #expect(template.targetName == target)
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
    func buildsAModuleThatVerifies(language: ModuleTemplate.Language) throws {
        let directory = try TemporaryDirectory()
        let template = try writeTemplate(language, in: directory)

        let (bundle, archive) = try PackageBuilder(packagePath: template.directory).build(output: nil)
        #expect(archive == directory.url("my-module/.build/flow-module/com.example.template-0.1.0.flowmodule"))
        #expect(bundle.url == directory.url("my-module/.build/flow-module/com.example.template").standardizedFileURL)
        #expect(bundle.binary.lastPathComponent == "libMyModule.dylib")
        #expect(try ModuleVerifier.verify(archive).name == "my-module")
        if language == .swift {
            try run("/usr/bin/env", ["swift", "test", "--package-path", template.directory.path])
        }
    }

    /// `FlowMetalLibrary` compiles the target's `Shaders/` once for both: `build` packs the metallib, and the tests find
    /// it in the target's resource bundle, as docs/module-sdk.md#display-graph-節點 tells authors.
    @Test func buildsShadersIntoTheModule() throws {
        let directory = try TemporaryDirectory()
        let template = try writeTemplate(.swift, in: directory)
        let packageFile = directory.url("my-module/Package.swift")
        let sdk = #"dependencies: [.product(name: "FlowModuleSDK", package: "flow-module-sdk")]"#
        let package = try String(contentsOf: packageFile, encoding: .utf8)
        #expect(package.contains(sdk))
        let plugin = #", exclude: ["Shaders"], plugins: [.plugin(name: "FlowMetalLibrary", package: "flow-module-sdk")]"#
        try package.replacingOccurrences(of: sdk, with: sdk + plugin).write(to: packageFile, atomically: true, encoding: .utf8)
        // The target's own Shaders/Include is on the include path, as is the SDK's.
        try directory.write("#define INVERT(color) (1 - (color))\n", to: "my-module/Sources/MyModule/Shaders/Include/Invert.h")
        try directory.write("""
        #include "Flow/ShaderABI.h"
        #include "Invert.h"

        kernel void invert(metal::texture2d<float, metal::access::read_write> picture [[texture(0)]], uint2 position [[thread_position_in_grid]]) {
            picture.write(INVERT(picture.read(position)), position);
        }

        """, to: "my-module/Sources/MyModule/Shaders/Invert.metal")
        try directory.write("""
        import Foundation
        @testable import MyModule
        import Testing

        // No GPU: CI's virtual machines have no Metal 4.
        @Test func findsTheLibrary() throws {
            let resources = try #require(Bundle.module.resourceURL)
            let library = try Data(contentsOf: resources.appending(path: "MyModule.metallib"))
            #expect(library.prefix(4) == Data("MTLB".utf8))
        }

        """, to: "my-module/Tests/MyModuleTests/ShaderTests.swift")

        let (_, archive) = try PackageBuilder(packagePath: template.directory).build(output: nil)
        let names = try ModuleArchive.entries(of: archive).map(\.name)
        #expect(names.contains("Contents/Resources/MyModule.metallib"))
        _ = try ModuleVerifier.verify(archive)
        try run("/usr/bin/env", ["swift", "test", "--package-path", template.directory.path, "--filter", "findsTheLibrary"])
    }

    /// The template in `directory/my-module`, depending on this checkout's SDK: its release is not reachable from tests.
    private func writeTemplate(_ language: ModuleTemplate.Language, in directory: TemporaryDirectory) throws -> ModuleTemplate {
        try copySDK(to: directory.url("flow-module-sdk"))
        let template = ModuleTemplate(directory: directory.url("my-module"), language: language, id: "com.example.template")
        try template.write()
        let packageFile = directory.url("my-module/Package.swift")
        let package = try String(contentsOf: packageFile, encoding: .utf8)
        #expect(package.contains(ModuleTemplate.sdkDependency))
        try package.replacingOccurrences(of: ModuleTemplate.sdkDependency, with: #".package(path: "../flow-module-sdk")"#)
            .write(to: packageFile, atomically: true, encoding: .utf8)
        return template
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
