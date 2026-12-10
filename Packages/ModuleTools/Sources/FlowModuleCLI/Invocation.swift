import FlowModuleFormat
import Foundation

/// What `flow-module` was asked to do (docs/architecture/modules.md#sdk).
enum Invocation: Equatable {
    case help
    case version
    /// `warning`: printed to standard error, e.g. for a deprecated option.
    case initialize(ModuleTemplate, warning: String? = nil)
    case build(PackageBuilder, output: URL?)
    case pack(ModulePacker, output: URL?)
    /// A `.flowmodule` file or a bundle directory.
    case verify(URL)
    case run(FlowLauncher)
    case install(FlowInstallHandoff)
    case test(ConformanceTest)
    case checksum([URL])

    static let usage = """
    Usage: flow-module <command> [<options>]
           flow-module --version

    Creates, builds, packs, and checks third-party Flow modules (.flowmodule).

    Commands:
      init [--lang swift|c|rust|cpp] --id <id> [--name <name>] [<dir>]
          Create a module project in <dir> (default: .): Swift with FlowModuleSDK (default), Rust with the
          flow-module-sdk crate, or C or C++ with flow_module.h
      build [--package-path <dir>] [--product <name>] [<bundle options>] [--output <file>]
          Build the project's dynamic library (SwiftPM, Cargo, or CMake) for arm64 in release, compile Shaders/*.metal
          of Cargo and CMake projects, and pack them with its flowmodule.json
          (default output: .build/flow-module/<id>-<version>.flowmodule)
      pack --binary <dylib> --manifest <file> [<bundle options>] [--output <file>]
          Pack a module built otherwise (default output: ./<id>-<version>.flowmodule)
      verify <file.flowmodule|bundle>
          Check a module against what Flow of this version loads
      run [--app <Flow.app>] [<file.flowmodule|bundle> | --package-path <dir> [--product <name>] [<bundle options>]]
          Build the project unless a module is given, then launch Flow with it (--module) until Flow quits
      install [--app <Flow.app>] <file.flowmodule>
          Open the module in Flow, which asks you to confirm installing it
      test [--spec] [--runner <path>] [--scenarios <dir>] [--scenario <name>]... <file.flowmodule|bundle>
          Run the conformance scenarios against a module through Flow's loader: those any module passes, or with --spec
          those of SDK/conformance/SPEC.md's example module; with flow-module-conformance (default: next to
          flow-module, else in PATH), built from a Flow checkout
      checksum <file>...
          Print SHA-256 checksums

    Bundle options:
      --resources <dir>      Copy into Contents/Resources
      --framework <dylib>    Copy into Contents/Frameworks, repeatable; load it from @loader_path/../Frameworks/

    Packing signs the dylibs ad hoc (codesign -s -) and checks the result as verify does.
    """

    /// Relative paths resolve against `currentDirectory`.
    init(arguments: [String], currentDirectory: URL) throws(UsageError) {
        if let invocation = Self.helpOrVersion(arguments) {
            self = invocation
            return
        }
        let command = arguments[0]
        let rest = arguments.dropFirst()
        let path = { (text: String, isDirectory: Bool) in Self.url(text, isDirectory: isDirectory, in: currentDirectory) }
        switch command {
        case "init":
            let options = try Options(rest, values: ["--id", "--name", "--lang"], flags: ["--c"])
            guard let id = try options.single("--id") else { throw UsageError("init needs --id") }
            let directory = try options.positional(atMost: 1).first.map { path($0, true) } ?? currentDirectory.standardizedFileURL
            let language = try Self.language(options)
            let warning = options.flags.contains("--c") ? "--c is deprecated; use --lang c" : nil
            self = try .initialize(ModuleTemplate(directory: directory, language: language, id: id, name: options.single("--name")), warning: warning)
        case "build":
            let options = try Options(rest, values: Self.buildOptions.union(["--output"]))
            _ = try options.positional(atMost: 0)
            self = try .build(Self.builder(options, currentDirectory: currentDirectory), output: options.single("--output").map { path($0, false) })
        case "pack":
            let options = try Options(rest, values: Self.bundleOptions.union(["--binary", "--manifest", "--output"]))
            _ = try options.positional(atMost: 0)
            guard let binary = try options.single("--binary") else { throw UsageError("pack needs --binary") }
            guard let manifest = try options.single("--manifest") else { throw UsageError("pack needs --manifest") }
            self = try .pack(
                ModulePacker(
                    binary: path(binary, false),
                    manifest: path(manifest, false),
                    contents: Self.contents(options, currentDirectory: currentDirectory)
                ),
                output: options.single("--output").map { path($0, false) }
            )
        case "verify":
            let options = try Options(rest)
            guard let module = try options.positional(atMost: 1).first else { throw UsageError("verify needs a module") }
            self = .verify(path(module, false))
        case "run":
            let options = try Options(rest, values: Self.buildOptions.union(["--app"]))
            let app = try options.single("--app").map { path($0, true) }
            if let module = try options.positional(atMost: 1).first {
                guard options.values.keys.allSatisfy({ $0 == "--app" }) else { throw UsageError("give a module or build options, not both") }
                self = .run(FlowLauncher(app: app, source: .module(path(module, false))))
            } else {
                self = try .run(FlowLauncher(app: app, source: .package(Self.builder(options, currentDirectory: currentDirectory))))
            }
        case "install":
            let options = try Options(rest, values: ["--app"])
            guard let module = try options.positional(atMost: 1).first else { throw UsageError("install needs a .flowmodule file") }
            self = try .install(FlowInstallHandoff(app: options.single("--app").map { path($0, true) }, module: path(module, false)))
        case "test":
            self = try .test(Self.conformanceTest(rest, currentDirectory: currentDirectory))
        case "checksum":
            let options = try Options(rest)
            guard !options.positionals.isEmpty else { throw UsageError("checksum needs a file") }
            self = .checksum(options.positionals.map { path($0, false) })
        default:
            throw UsageError("unknown command: \(command)")
        }
    }

    /// `.help` for no command or a help option before `--`, `.version` for `--version`; `nil` for a command to parse.
    private static func helpOrVersion(_ arguments: [String]) -> Self? {
        guard let command = arguments.first, !["-h", "--help", "help"].contains(command) else { return .help }
        if command == "--version" { return .version }
        let options = arguments.dropFirst().prefix { $0 != "--" }
        return options.contains { $0 == "-h" || $0 == "--help" } ? .help : nil
    }

    /// `--version`: the SDK whose capabilities this flow-module checks against, as `HostSupport.flow`.
    static var versionText: String {
        let host = HostSupport.flow
        return """
        flow-module (SDK \(ModuleTemplate.sdkVersion))
        ABI: \(host.abiMajors.map(String.init).joined(separator: ", "))
        Capabilities: \(list(host.capabilities))
        """
    }

    static func list(_ capabilities: Set<String>) -> String {
        capabilities.sorted().joined(separator: ", ")
    }

    private static let bundleOptions: Set<String> = ["--resources", "--framework"]
    private static let buildOptions = bundleOptions.union(["--package-path", "--product"])

    private static func language(_ options: Options) throws(UsageError) -> ModuleTemplate.Language {
        let name = try options.single("--lang")
        if options.flags.contains("--c") {
            guard name == nil else { throw UsageError("--c is --lang c; give one") }
            return .c
        }
        guard let name else { return .swift }
        guard let language = ModuleTemplate.Language(rawValue: name) else {
            throw UsageError("unknown language \(name): use \(ModuleTemplate.Language.allCases.map(\.rawValue).joined(separator: ", "))")
        }
        return language
    }

    private static func conformanceTest(_ arguments: ArraySlice<String>, currentDirectory: URL) throws(UsageError) -> ConformanceTest {
        let options = try Options(arguments, values: ["--runner", "--scenarios", "--scenario"], flags: ["--spec"])
        guard let module = try options.positional(atMost: 1).first else { throw UsageError("test needs a module") }
        return try ConformanceTest(
            spec: options.flags.contains("--spec"),
            runner: options.single("--runner").map { url($0, isDirectory: false, in: currentDirectory) },
            scenarios: options.single("--scenarios").map { url($0, isDirectory: true, in: currentDirectory) },
            names: options.values["--scenario"] ?? [],
            module: url(module, isDirectory: false, in: currentDirectory)
        )
    }

    private static func builder(_ options: Options, currentDirectory: URL) throws(UsageError) -> PackageBuilder {
        try PackageBuilder(
            packagePath: options.single("--package-path").map { url($0, isDirectory: true, in: currentDirectory) } ?? currentDirectory.standardizedFileURL,
            product: options.single("--product"),
            contents: contents(options, currentDirectory: currentDirectory)
        )
    }

    private static func contents(_ options: Options, currentDirectory: URL) throws(UsageError) -> BundleContents {
        try BundleContents(
            resources: options.single("--resources").map { url($0, isDirectory: true, in: currentDirectory) },
            frameworks: (options.values["--framework"] ?? []).map { url($0, isDirectory: false, in: currentDirectory) }
        )
    }

    static func url(_ text: String, isDirectory: Bool, in currentDirectory: URL) -> URL {
        let path = (text as NSString).expandingTildeInPath
        return URL(filePath: path, directoryHint: isDirectory ? .isDirectory : .notDirectory, relativeTo: currentDirectory).absoluteURL.standardizedFileURL
    }
}

/// A command's options (`--name value` or `--name=value`) and other arguments; `--` ends the options.
private struct Options {
    var values: [String: [String]] = [:]
    var flags: Set<String> = []
    var positionals: [String] = []

    init(_ arguments: ArraySlice<String>, values valueNames: Set<String> = [], flags flagNames: Set<String> = []) throws(UsageError) {
        var arguments = arguments
        var optionsEnded = false
        while let argument = arguments.popFirst() {
            guard !optionsEnded, argument.hasPrefix("-"), argument != "-" else {
                positionals.append(argument)
                continue
            }
            let parts = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = String(parts[0])
            let value = parts.count > 1 ? String(parts[1]) : nil
            if name == "--" {
                optionsEnded = true
            } else if flagNames.contains(name) {
                guard value == nil else { throw UsageError("\(name) takes no value") }
                flags.insert(name)
            } else if valueNames.contains(name) {
                guard let value = value ?? arguments.popFirst(), !value.isEmpty else { throw UsageError("\(name) needs a value") }
                values[name, default: []].append(value)
            } else {
                throw UsageError("unknown option: \(name)")
            }
        }
    }

    /// The value of an option given at most once.
    func single(_ name: String) throws(UsageError) -> String? {
        guard let list = values[name] else { return nil }
        guard list.count == 1 else { throw UsageError("\(name) given more than once") }
        return list.first
    }

    func positional(atMost limit: Int) throws(UsageError) -> [String] {
        guard positionals.count <= limit else { throw UsageError("unexpected argument: \(positionals[limit])") }
        return positionals
    }
}

/// An invalid invocation; exits 64 (`EX_USAGE`) with the message.
struct UsageError: Error, Equatable, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}
