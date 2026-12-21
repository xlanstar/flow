@testable import FlowModuleCLI
import Foundation
import Testing

struct InvocationTests {
    let cwd = URL(filePath: "/Users/me/Modules/av1", directoryHint: .isDirectory)

    private func parse(_ arguments: String...) throws(UsageError) -> Invocation {
        try Invocation(arguments: arguments, currentDirectory: cwd)
    }

    private func file(_ path: String) -> URL {
        URL(filePath: path, directoryHint: .notDirectory)
    }

    private func directory(_ path: String) -> URL {
        URL(filePath: path, directoryHint: .isDirectory)
    }

    @Test func help() throws {
        #expect(try parse() == .help(nil))
        #expect(try parse("help") == .help(nil))
        #expect(try parse("--help") == .help(nil))
        #expect(try parse("help", "init") == .help(.initialize))
        #expect(try parse("pack", "--binary", "a.dylib", "-h") == .help(.pack))
        #expect(try parse("test", "--help") == .help(.test))
        #expect(try parse("checksum", "--", "--help") == .checksum([file("/Users/me/Modules/av1/--help")]))
    }

    /// Each command's help starts with its usage, which a usage error shows; the usage lists every command.
    @Test(arguments: Command.allCases) func commandHelp(command: Command) {
        #expect(command.help.hasPrefix("Usage: flow-module \(command.rawValue) "))
        #expect(command.synopsis.hasPrefix("flow-module \(command.rawValue) "))
        #expect(Command.usage.contains("  \(command.rawValue) "))
    }

    /// What an author compares with the capabilities a module requires.
    @Test func version() throws {
        #expect(try parse("--version") == .version)
        #expect(Invocation.versionText.hasPrefix(
            "flow-module (ABI 0, Swift SDK \(ModuleTemplate.swiftSDKVersion), Rust SDK \(ModuleTemplate.rustSDKVersion))\n"
        ))
        #expect(Invocation.versionText.contains("display.node, display.node.metal4"))
    }

    @Test func initializesSwiftInTheCurrentDirectory() throws {
        let expected = ModuleTemplate(directory: directory("/Users/me/Modules/av1"), language: .swift, id: "com.example.av1")
        #expect(try parse("init", "--id", "com.example.av1") == .initialize(expected))
    }

    @Test(arguments: ModuleTemplate.Language.allCases)
    func initializesALanguageInADirectory(language: ModuleTemplate.Language) throws {
        let expected = ModuleTemplate(
            directory: directory("/Users/me/Modules/new"), language: language, id: "com.example.new", name: "New One",
            sdk: directory("/Users/me/flow"), givenPath: "../new"
        )
        let invocation = try parse("init", "../new", "--lang", language.rawValue, "--id=com.example.new", "--name", "New One", "--sdk", "../../flow")
        #expect(invocation == .initialize(expected))
    }

    /// `--c` stays for one version, with a warning.
    @Test func initializesCWithTheDeprecatedOption() throws {
        let expected = ModuleTemplate(directory: directory("/Users/me/Modules/av1"), language: .c, id: "com.example.av1")
        #expect(try parse("init", "--c", "--id", "com.example.av1") == .initialize(expected, warning: "--c is deprecated; use --lang c"))
    }

    @Test func builds() throws {
        #expect(try parse("build") == .build(PackageBuilder(packagePath: directory("/Users/me/Modules/av1")), output: nil))
        let builder = PackageBuilder(
            packagePath: directory("/tmp/pkg"), product: "AV1",
            contents: BundleContents(resources: directory("/Users/me/Modules/av1/res"), frameworks: [file("/a.dylib"), file("/b.dylib")])
        )
        let invocation = try parse(
            "build", "--package-path", "/tmp/pkg", "--product", "AV1", "--resources", "res", "--framework", "/a.dylib", "--framework=/b.dylib",
            "--output", "out.flowmodule"
        )
        #expect(invocation == .build(builder, output: file("/Users/me/Modules/av1/out.flowmodule")))
    }

    @Test func packs() throws {
        let packer = ModulePacker(binary: file("/Users/me/Modules/av1/lib/AV1.dylib"), manifest: file("/Users/me/Modules/av1/flowmodule.json"))
        #expect(try parse("pack", "--manifest", "flowmodule.json", "--binary", "lib/AV1.dylib") == .pack(packer, output: nil))
    }

    @Test func verifyAndChecksum() throws {
        #expect(try parse("verify", "~/a.flowmodule") ==
            .verify(.file(FileManager.default.homeDirectoryForCurrentUser.appending(path: "a.flowmodule").standardizedFileURL)))
        #expect(try parse("verify") == .verify(.project(directory("/Users/me/Modules/av1"))))
        #expect(try parse("verify", "--package-path", "../hello") == .verify(.project(directory("/Users/me/Modules/hello"))))
        #expect(try parse("checksum", "a.flowmodule", "/b.flowmodule") == .checksum([file("/Users/me/Modules/av1/a.flowmodule"), file("/b.flowmodule")]))
    }

    @Test func lintsTheCatalog() throws {
        let defaultList = CatalogLint(file: file("/Users/me/Modules/av1/community/modules.json"), offline: false)
        #expect(try parse("catalog", "lint") == .catalogLint(defaultList))
        #expect(try parse("catalog", "lint", "--offline", "/a.json") == .catalogLint(CatalogLint(file: file("/a.json"), offline: true)))
    }

    @Test func runs() throws {
        let builder = PackageBuilder(packagePath: directory("/Users/me/Modules/av1"), product: "AV1")
        #expect(try parse("run", "--product", "AV1") == .run(FlowLauncher(source: .package(builder))))
        let module = FlowLauncher(app: directory("/Applications/Flow.app"), source: .module(file("/Users/me/Modules/av1/a.flowmodule")))
        #expect(try parse("run", "--app", "/Applications/Flow.app", "a.flowmodule") == .run(module))
    }

    @Test func installs() throws {
        #expect(try parse("install", "a.flowmodule") == .install(FlowInstallHandoff(module: .file(file("/Users/me/Modules/av1/a.flowmodule")))))
        let handoff = FlowInstallHandoff(app: directory("/Applications/Flow.app"), module: .file(file("/tmp/a.flowmodule")))
        #expect(try parse("install", "--app", "/Applications/Flow.app", "/tmp/a.flowmodule") == .install(handoff))
        #expect(try parse("install") == .install(FlowInstallHandoff(module: .project(directory("/Users/me/Modules/av1")))))
    }

    @Test func tests() throws {
        #expect(try parse("test", "a.flowmodule") == .test(ConformanceTest(module: .file(file("/Users/me/Modules/av1/a.flowmodule")))))
        let test = ConformanceTest(
            runner: file("/flow/runner"), scenarios: directory("/flow/scenarios"), names: ["retire", "revoked"], module: .file(file("/tmp/bundle"))
        )
        #expect(try parse("test", "--runner", "/flow/runner", "--scenarios=/flow/scenarios", "--scenario", "retire", "--scenario", "revoked", "/tmp/bundle")
            == .test(test))
        #expect(try parse("test", "--spec", "a.flowmodule") == .test(ConformanceTest(spec: true, module: .file(file("/Users/me/Modules/av1/a.flowmodule")))))
        #expect(try parse("test") == .test(ConformanceTest(module: .project(directory("/Users/me/Modules/av1")))))
    }

    /// An error names the command whose usage to show, but for no command.
    @Test(arguments: [
        (["bogus"], "unknown command: bogus"),
        (["help", "bogus"], "unknown command: bogus"),
        (["help", "init", "build"], "help takes one command"),
    ])
    func rejectsACommand(arguments: [String], message: String) {
        #expect(throws: UsageError(message)) { try Invocation(arguments: arguments, currentDirectory: cwd) }
    }

    @Test(arguments: [
        (["init"], "init needs --id, e.g. --id com.example.hello"),
        (["init", "--id", "com.example.a", "a", "b"], "unexpected argument: b"),
        (["init", "--c=yes", "--id", "com.example.a"], "--c takes no value"),
        (["init", "--id"], "--id needs a value"),
        (["init", "--id="], "--id needs a value"),
        (["init", "--id", "a.b", "--id", "c.d"], "--id given more than once"),
        (["init", "--id", "a.b", "--lang", "go"], "unknown language go: use swift, c, rust, cpp"),
        (["init", "--id", "a.b", "--lang", "c", "--c"], "--c is --lang c; give one"),
        (["build", "--binary", "a.dylib"], "unknown option: --binary"),
        (["build", "x"], "unexpected argument: x"),
        (["pack", "--manifest", "m.json"], "pack needs --binary"),
        (["pack", "--binary", "a.dylib"], "pack needs --manifest"),
        (["verify", "a", "b"], "unexpected argument: b"),
        (["verify", "--package-path", ".", "a"], "give a module or --package-path, not both"),
        (["run", "a.flowmodule", "--product", "AV1"], "give a module or build options, not both"),
        (["install", "a.flowmodule", "--product", "AV1"], "unknown option: --product"),
        (["test", "a", "--runner", "x", "--runner", "y"], "--runner given more than once"),
        (["checksum"], "checksum needs a file"),
        (["catalog"], "catalog needs a subcommand: lint"),
        (["catalog", "check"], "catalog needs a subcommand: lint"),
        (["catalog", "lint", "a.json", "b.json"], "unexpected argument: b.json"),
    ])
    func rejects(arguments: [String], message: String) throws {
        let command = try #require(Command(rawValue: arguments[0]))
        #expect(throws: UsageError(message, command: command)) { try Invocation(arguments: arguments, currentDirectory: cwd) }
    }
}
