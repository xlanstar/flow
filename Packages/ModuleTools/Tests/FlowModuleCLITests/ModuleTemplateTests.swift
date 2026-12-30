@testable import FlowModuleCLI
import FlowModuleFormat
import Foundation
import Testing

/// Whether `tool` is in PATH: machines without Rust or CMake skip those templates.
private func installed(_ tool: String) -> Bool {
    (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").contains { FileManager.default.isExecutableFile(atPath: "\($0)/\(tool)") }
}

@Suite(.templateProjects)
struct ModuleTemplateTests {
    @Test(arguments: [
        ("my-av1", "MyAv1", "my_av1", "My Av1"), ("av1", "Av1", "av1", "Av1"), ("Already Named", "AlreadyNamed", "already_named", "Already Named"),
        ("2d", "Module2d", "module_2d", "2d"), ("déjà", "DJ", "d_j", "Déjà"), ("hello-c", "HelloC", "hello_c", "Hello C"),
    ])
    func namesTheTargetAfterTheDirectory(directory: String, target: String, crate: String, name: String) {
        let template = ModuleTemplate(directory: URL(filePath: "/tmp/\(directory)", directoryHint: .isDirectory), language: .swift, id: "a.b")
        #expect(template.targetName == target)
        #expect(template.crateName == crate)
        #expect(template.displayName == name)
    }

    /// The Swift and Rust templates' type, the same in both: no `ModuleModule`.
    @Test(arguments: [("hello", "HelloModule"), ("hello-module", "HelloModule"), ("module", "Module")])
    func namesTheModuleType(directory: String, type: String) throws {
        let url = URL(filePath: "/tmp/\(directory)", directoryHint: .isDirectory)
        let swift = ModuleTemplate(directory: url, language: .swift, id: "a.b")
        #expect(swift.typeName == type)
        let source = try #require(swift.files().first { $0.path.hasPrefix("Sources/") && $0.path.hasSuffix(".swift") })
        #expect(source.contents.contains("final class \(type): FlowModule"))
        let rust = try #require(ModuleTemplate(directory: url, language: .rust, id: "a.b").files().first { $0.path == "src/lib.rs" })
        #expect(rust.contents.contains("pub struct \(type) {"))
    }

    /// Each template in SDK/, embedded, with the names of `init` in place of the template's.
    @Test(arguments: [
        (ModuleTemplate.Language.swift, [
            "Package.swift", "Sources/HelloAv1/HelloAv1.swift", "Sources/HelloAv1/Shaders/.gitkeep", "Tests/HelloAv1Tests/HelloAv1Tests.swift",
        ]),
        (.c, ["Package.swift", "Sources/HelloAv1/HelloAv1.c", "Sources/HelloAv1/Shaders/.gitkeep", "Tests/HelloAv1Tests/HelloAv1Tests.swift"]),
        (.rust, ["Cargo.toml", "src/lib.rs", "tests/hello_av1.rs"]),
        (.cpp, ["CMakeLists.txt", "Sources/HelloAv1.cpp", "Tests/HelloAv1Tests.cpp"]),
    ])
    func replacesTheTemplatesNames(language: ModuleTemplate.Language, sources: [String]) throws {
        let template = ModuleTemplate(directory: URL(filePath: "/tmp/hello-av1", directoryHint: .isDirectory), language: language, id: "com.example.av1")
        let files = try template.files()
        #expect(files.map(\.path).sorted() == ([".gitignore", "flowmodule.json"] + sources).sorted())
        for file in files {
            for name in ["MyModule", "my_module", "com.example.mymodule", "com_example_mymodule"] {
                #expect(!file.path.contains(name) && !file.contents.contains(name), "\(file.path) has \(name)")
            }
        }
        if language == .rust {
            #expect(try #require(files.first { $0.path == "Cargo.toml" }).contents.contains(#"name = "hello_av1""#))
        }
    }

    /// The Swift template's alias of FlowModuleSDK, after the id: `-` as `__`, so that `a-b.c` and `a.b.c` differ.
    @Test(arguments: [("com.example.av1", "FlowModuleSDK_com_example_av1"), ("com.my-company.av1", "FlowModuleSDK_com_my__company_av1")])
    func namesTheSDKAfterTheID(id: String, alias: String) throws {
        let template = ModuleTemplate(directory: URL(filePath: "/tmp/av1", directoryHint: .isDirectory), language: .swift, id: id)
        let package = try #require(template.files().first { $0.path == "Package.swift" }).contents
        #expect(package.contains(#".product(name: "FlowModuleSDK", package: "flow-module-sdk", moduleAliases: ["FlowModuleSDK": "\#(alias)"])"#))
    }

    @Test func namesTheProjectAsItsLanguageDoes() {
        let directory = URL(filePath: "/tmp/hello-av1", directoryHint: .isDirectory)
        #expect(ModuleTemplate(directory: directory, language: .rust, id: "a.b").projectName == "hello_av1")
        #expect(ModuleTemplate(directory: directory, language: .cpp, id: "a.b").projectName == "HelloAv1")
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

    @Test(arguments: [
        ("av1", "invalid module id av1: use reverse DNS, e.g. com.example.hello (letters, digits, and -, with dots)"),
        ("dev.lanstar.flow.av1", "module id dev.lanstar.flow.av1 uses the reserved prefix dev.lanstar.flow."),
    ])
    func rejectsAnID(id: String, message: String) {
        let template = ModuleTemplate(directory: URL(filePath: "/tmp/av1", directoryHint: .isDirectory), language: .swift, id: id)
        #expect(throws: ToolError(message)) { try template.files() }
    }

    /// The next steps, from the directory as given, with the language's unit tests.
    @Test func summarizesTheNextSteps() {
        let directory = URL(filePath: "/tmp/hello world", directoryHint: .isDirectory)
        let swift = ModuleTemplate(directory: directory, language: .swift, id: "com.example.hello", givenPath: "hello world")
        #expect(swift.summary == """
        Created HelloWorld: a Swift module, id com.example.hello, name "Hello World" (see flowmodule.json).
        Next:
          cd 'hello world'
          swift test         # unit tests, with a fake Flow
          flow-module build  # .build/flow-module/com.example.hello-0.1.0.flowmodule
          flow-module test   # checks it through Flow's loader
          flow-module run    # opens it in a new Flow
        """)
        let cpp = ModuleTemplate(directory: directory, language: .cpp, id: "com.example.hello", name: "Hi")
        #expect(cpp.summary == """
        Created HelloWorld: a C++ module, id com.example.hello, name "Hi" (see flowmodule.json).
        Next:
          flow-module build              # .build/flow-module/com.example.hello-0.1.0.flowmodule
          ctest --test-dir .build/cmake  # unit tests, with a fake Flow
          flow-module test               # checks it through Flow's loader
          flow-module run                # opens it in a new Flow
        """)
    }

    /// `--sdk`: the checkout's SDK instead of the released one, in each build system's way.
    @Test(arguments: [
        (ModuleTemplate.Language.swift, "Package.swift", #".package(path: "<checkout>/Packages/ModuleSDK")"#),
        (.c, "Package.swift", #"package: "ModuleSDK")"#),
        (.rust, "Cargo.toml", #"[patch.crates-io]\#nflow-module-sdk = { path = "<checkout>/SDK/rust/flow-module-sdk" }"#),
        (.cpp, "CMakeLists.txt", #"set(FETCHCONTENT_SOURCE_DIR_FLOW_MODULE_SDK "<checkout>/Packages/ModuleSDK")\#nFetchContent_MakeAvailable"#),
    ])
    func usesTheSDKOfACheckout(language: ModuleTemplate.Language, file: String, expected: String) throws {
        let checkout = try TemporaryDirectory()
        try checkout.write("", to: "Packages/ModuleSDK/Package.swift")
        try checkout.write("", to: "SDK/rust/flow-module-sdk/Cargo.toml")
        let template = ModuleTemplate(directory: URL(filePath: "/tmp/av1", directoryHint: .isDirectory), language: language, id: "a.b", sdk: checkout.url)
        let contents = try #require(template.files().first { $0.path == file }).contents
        #expect(contents.contains(expected.replacingOccurrences(of: "<checkout>", with: checkout.url.path)))
        #expect(!contents.contains(#"package: "flow-module-sdk""#))
        if language == .swift { #expect(contents.contains(#"moduleAliases: ["FlowModuleSDK": "FlowModuleSDK_a_b"]"#)) }
        let notCheckout = ModuleTemplate(
            directory: URL(filePath: "/tmp/av1", directoryHint: .isDirectory),
            language: language,
            id: "a.b",
            sdk: URL(filePath: "/tmp")
        )
        #expect(throws: ToolError.self) { try notCheckout.files() }
    }

    @Test func replacesNoFile() throws {
        let directory = try TemporaryDirectory()
        try directory.write("// mine", to: "av1/Package.swift")
        let template = ModuleTemplate(directory: directory.url("av1"), language: .swift, id: "com.example.av1")
        #expect(throws: ToolError("Package.swift already exists in \(directory.url("av1").path)")) { try template.write() }
        #expect(!FileManager.default.fileExists(atPath: directory.url("av1/flowmodule.json").path))
        #expect(try String(contentsOf: directory.url("av1/Package.swift"), encoding: .utf8) == "// mine")
    }

    /// `init`, `build`, and `verify` end to end, against this checkout's SDK; the template's own tests pass, the C one's
    /// through `TestHost()`.
    @Test(arguments: [ModuleTemplate.Language.swift, .c])
    func buildsASwiftPMModuleThatVerifies(language: ModuleTemplate.Language) async throws {
        let built = try await #require(TemplateProjects.current).plain(language)
        expectBuild(built, binary: "libHelloAv1.dylib")
    }

    /// The SDK's classes in the built Swift template are named after the module's id, not FlowModuleSDK: two Swift
    /// modules in Flow have none in common.
    @Test func namesTheSDKsClassesAfterTheID() async throws {
        let built = try await #require(TemplateProjects.current).plain(.swift)
        let alias = ModuleTemplate.sdkAlias(id: "com.example.template")
        #expect(built.binaryData.range(of: Data("_TtC\(alias.utf8.count)\(alias)".utf8)) != nil)
        #expect(built.binaryData.range(of: Data("_TtC13FlowModuleSDK".utf8)) == nil)
    }

    /// `build` warns of a binary with classes of a module named FlowModuleSDK, as a project without the alias has.
    @Test func warnsOfTheSDKsClassesUnderItsOwnName() throws {
        let directory = try TemporaryDirectory()
        let source = try directory.write("public final class Kernel {}\n", to: "Kernel.swift")
        let binaries = try ["FlowModuleSDK", ModuleTemplate.sdkAlias(id: "com.example.av1")].map { name in
            let binary = directory.url("lib\(name).dylib")
            try run("/usr/bin/xcrun", ["swiftc", "-emit-library", "-module-name", name, "-o", binary.path, source.path])
            return binary
        }
        #expect(PackageBuilder.sdkAliasWarning(binary: binaries[0], id: "com.example.av1") == """
        libFlowModuleSDK.dylib has FlowModuleSDK's classes under the SDK's own name, as other Swift modules in Flow may; in \
        Package.swift, add moduleAliases: ["FlowModuleSDK": "FlowModuleSDK_com_example_av1"] to the FlowModuleSDK product
        """)
        #expect(PackageBuilder.sdkAliasWarning(binary: binaries[1], id: "com.example.av1") == nil)
    }

    /// The Rust template, with shaders at the root that `build` compiles with the Shader ABI headers; its tests pass.
    /// Offline, with SDK/rust's crates.
    @Test(.enabled(if: installed("cargo"))) func buildsACargoModuleThatVerifies() throws {
        let directory = try TemporaryDirectory()
        let template = try writeTemplate(.rust, to: directory.url("hello-av1"))
        try Self.writeShaders(to: directory.url("hello-av1/Shaders"))
        try Self.lockToSDKCrates(template.directory)
        try directory.write("MIT", to: "hello-av1/LICENSE.txt")
        let built = try TemplateBuild(template)
        expectBuild(built, binary: "libhello_av1.dylib")
        #expect(built.entries.contains("Contents/Resources/hello_av1.metallib"))
        #expect(built.entries.contains("Contents/Resources/LICENSE.txt"))
        try run("/usr/bin/env", ["cargo", "test", "--offline", "--manifest-path", directory.url("hello-av1/Cargo.toml").path])
    }

    /// Locks the Rust project at `project` to SDK/rust's Cargo.lock, all of it in Cargo's cache: `build`, which has no
    /// `--offline`, then needs no crates.io index, whose lookups took up to 30 s.
    private static func lockToSDKCrates(_ project: URL) throws {
        try FileManager.default.copyItem(at: checkout.appending(path: "SDK/rust/Cargo.lock"), to: project.appending(path: "Cargo.lock"))
        do {
            try run("/usr/bin/env", ["cargo", "fetch", "--offline", "--manifest-path", project.appending(path: "Cargo.toml").path])
        } catch {
            throw FixtureError(
                message: "SDK/rust's crates are not in Cargo's cache; build SDK/rust first, or cargo fetch --manifest-path SDK/rust/Cargo.toml: \(error)"
            )
        }
    }

    /// The C++ template, built by CMake with the SDK's header; its tests pass under ctest.
    @Test(.enabled(if: installed("cmake"))) func buildsACMakeModuleThatVerifies() throws {
        let directory = try TemporaryDirectory()
        let template = try writeTemplate(.cpp, to: directory.url("hello-av1"))
        try directory.write("MIT", to: "hello-av1/LICENSE.md")
        let built = try TemplateBuild(template)
        expectBuild(built, binary: "libHelloAv1.dylib")
        #expect(built.entries.contains("Contents/Resources/LICENSE.md"))
        try run("/usr/bin/env", ["ctest", "--test-dir", directory.url("hello-av1/.build/cmake").path, "--output-on-failure"])
    }

    /// The template's `FlowMetalLibrary` compiles the target's `Shaders/` once for both: `build` packs the metallib, and
    /// the tests find it in the target's resource bundle, as docs/module-sdk.md#testing tells authors: through
    /// `Bundle.module` in Swift, next to the test bundle for a C target, which has no `Bundle.module`. So with the
    /// target's other resources, a file and a folder here.
    @Test(arguments: [ModuleTemplate.Language.swift, .c])
    func packsTheTargetsResources(language: ModuleTemplate.Language) async throws {
        let projects = try #require(TemplateProjects.current)
        let built = try await projects.withTemplate(language) { template in
            try Self.writeShaders(to: template.directory.appending(path: "Sources/HelloAv1/Shaders"))
            try "MIT".write(to: template.directory.appending(path: "LICENSE"), atomically: true, encoding: .utf8)
            try Self.addResources(to: template.directory)
            let resources = language == .swift ? """
            let resources = try #require(Bundle.module.resourceURL)
            """ : """
            let products = Bundle(for: TestBundle.self).bundleURL.deletingLastPathComponent()
            let resources = try #require(Bundle(url: products.appending(path: "HelloAv1_HelloAv1.bundle"))?.resourceURL)
            """
            try """
            import Foundation
            \(language == .swift ? "@testable import HelloAv1" : "")
            import Testing

            private final class TestBundle {}

            // No GPU: CI's virtual machines have no Metal 4.
            @Test func findsTheLibrary() throws {
                \(resources)
                let library = try Data(contentsOf: resources.appending(path: "HelloAv1.metallib"))
                #expect(library.prefix(4) == Data("MTLB".utf8))
            }

            """.write(to: template.directory.appending(path: "Tests/HelloAv1Tests/ShaderTests.swift"), atomically: true, encoding: .utf8)
            async let built = TemplateBuild(template)
            async let tested: Void = projects.test(template, filter: "findsTheLibrary")
            return try await (built, tested).0
        }
        #expect(Set(built.entries.filter { $0.hasPrefix("Contents/Resources/") && !$0.hasSuffix("/") }) == [
            "Contents/Resources/HelloAv1.metallib", "Contents/Resources/LICENSE", "Contents/Resources/Models/small.weights",
            "Contents/Resources/large.weights",
        ])
    }

    /// Resources of the target of the SwiftPM project at `directory`: `large.weights`, and the folder `Models`.
    private static func addResources(to directory: URL) throws {
        let models = directory.appending(path: "Sources/HelloAv1/Data/Models", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        try "large".write(to: models.appending(path: "../large.weights"), atomically: true, encoding: .utf8)
        try "small".write(to: models.appending(path: "small.weights"), atomically: true, encoding: .utf8)
        let manifest = directory.appending(path: "Package.swift")
        let excluded = #"exclude: ["Shaders"],"#
        let package = try String(contentsOf: manifest, encoding: .utf8)
        try #require(package.contains(excluded))
        try package.replacing(excluded, with: excluded + #" resources: [.copy("Data/large.weights"), .copy("Data/Models")],"#)
            .write(to: manifest, atomically: true, encoding: .utf8)
    }

    /// A new version replaces the archives of others, which `verify` and `test` would not tell apart.
    /// A build written elsewhere (`--output`) leaves them.
    @Test func replacesTheArchivesOfOtherVersions() async throws {
        try await #require(TemplateProjects.current).withTemplate(.c) { template in
            let flowModule = template.directory.appending(path: ".build/flow-module")
            try FileManager.default.createDirectory(at: flowModule, withIntermediateDirectories: true)
            let old = flowModule.appending(path: "com.example.template-0.0.1.flowmodule")
            let other = flowModule.appending(path: "com.example.template-other-1.0.0.flowmodule")
            try Data().write(to: old)
            try Data().write(to: other)
            let elsewhere = template.directory.deletingLastPathComponent().appending(path: "elsewhere.flowmodule")
            _ = try PackageBuilder(packagePath: template.directory).build(output: elsewhere)
            #expect(FileManager.default.fileExists(atPath: old.path))
            let (_, archive) = try PackageBuilder(packagePath: template.directory).build(output: nil)
            #expect(!FileManager.default.fileExists(atPath: old.path))
            #expect(FileManager.default.fileExists(atPath: other.path))
            #expect(try ModuleLocation.project(template.directory).url() == archive)
        }
    }

    /// Before building: the manifest's version must be Cargo's, and Flow must have what it requires.
    @Test func checksTheManifestBeforeBuilding() throws {
        let directory = try TemporaryDirectory()
        try directory.write("[package]\nname = \"av1\"\nversion = \"0.2.0\"\n[lib]\ncrate-type = [\"cdylib\"]\n", to: "Cargo.toml")
        try directory.write("", to: "src/lib.rs")
        try directory.writeManifest(["version": "0.1.0", "requires": ["video.decoders"]])
        let supported = HostSupport.flow.capabilities.sorted().joined(separator: ", ")
        #expect(throws: ToolError(
            "missing capabilities: video.decoders (did you mean video.decoder?); this flow-module supports \(supported) and may be older than the module's SDK"
        )) {
            try PackageBuilder(packagePath: directory.url).build(output: nil)
        }
        try directory.writeManifest(["version": "0.1.0"])
        if installed("cargo") {
            #expect(throws: ToolError("Cargo.toml has version 0.2.0, flowmodule.json 0.1.0: make them the same")) {
                try PackageBuilder(packagePath: directory.url).build(output: nil)
            }
        }
    }

    @Test func namesTheMissingMetalToolchain() {
        #expect(throws: ToolError("Display Graph shaders need Xcode's Metal Toolchain: xcodebuild -downloadComponent MetalToolchain")) {
            try PackageBuilder.checkMetalToolchain(xcrun: "/usr/bin/false")
        }
    }

    @Test func refusesADirectoryWithoutAProject() throws {
        let directory = try TemporaryDirectory()
        try directory.writeManifest()
        #expect(throws: ToolError("no Package.swift, Cargo.toml, or CMakeLists.txt in \(directory.url.path)")) {
            try PackageBuilder(packagePath: directory.url).build(output: nil)
        }
    }

    /// Expects `built` where `build` puts it, with `binary`, verified, and without the local symbols, which its `.dSYM` has.
    private func expectBuild(_ built: TemplateBuild, binary: String) {
        #expect(built.archive == built.project.appending(path: ".build/flow-module/com.example.template-0.1.0.flowmodule"))
        #expect(built.bundle == built.project.appending(path: ".build/flow-module/com.example.template").standardizedFileURL)
        #expect(built.binary == binary)
        #expect(built.verifiedName == "Hello Av1")
        #expect(built.symbols.localFunctions.isEmpty)
        #expect(!built.keptSymbols.localFunctions.isEmpty)
        #expect(built.keptSymbols.uuid == built.symbols.uuid)
    }

    /// A shader that includes the Shader ABI and a header of its own `Shaders/Include/`.
    private static func writeShaders(to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory.appending(path: "Include"), withIntermediateDirectories: true)
        try "#define INVERT(color) (1 - (color))\n".write(to: directory.appending(path: "Include/Invert.h"), atomically: true, encoding: .utf8)
        try """
        #include "Flow/ShaderABI.h"
        #include "Invert.h"

        kernel void invert(metal::texture2d<float, metal::access::read_write> picture [[texture(0)]], uint2 position [[thread_position_in_grid]]) {
            picture.write(INVERT(picture.read(position)), position);
        }

        """.write(to: directory.appending(path: "Invert.metal"), atomically: true, encoding: .utf8)
    }
}
