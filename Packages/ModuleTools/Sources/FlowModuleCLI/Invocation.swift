import FlowModuleFormat
import Foundation

/// What `flow-module` was asked to do (docs/architecture/modules.md#sdk).
enum Invocation: Equatable {
    /// The usage, or a command's help.
    case help(Command?)
    case version
    /// `warning`: printed to standard error, e.g. for a deprecated option.
    case initialize(ModuleTemplate, warning: String? = nil)
    case build(PackageBuilder, output: URL?)
    case pack(ModulePacker, output: URL?)
    case verify(ModuleLocation)
    case run(FlowLauncher)
    case install(FlowInstallHandoff)
    case test(ConformanceTest)
    case checksum([URL])
    case catalogLint(CatalogLint)

    /// Relative paths resolve against `currentDirectory`.
    init(arguments: [String], currentDirectory: URL) throws(UsageError) {
        guard let first = arguments.first, !["-h", "--help"].contains(first) else {
            self = .help(nil)
            return
        }
        if first == "--version" {
            self = .version
            return
        }
        if first == "help" {
            let named = try arguments.dropFirst().map { name throws(UsageError) in
                guard let command = Command(rawValue: name) else { throw UsageError("unknown command: \(name)") }
                return command
            }
            guard named.count <= 1 else { throw UsageError("help takes one command") }
            self = .help(named.first)
            return
        }
        guard let command = Command(rawValue: first) else { throw UsageError("unknown command: \(first)") }
        let rest = arguments.dropFirst()
        if rest.prefix(while: { $0 != "--" }).contains(where: { $0 == "-h" || $0 == "--help" }) {
            self = .help(command)
            return
        }
        do {
            self = try Self.parse(command, rest, currentDirectory: currentDirectory)
        } catch {
            throw UsageError(error.description, command: command)
        }
    }

    private static func parse(_ command: Command, _ rest: ArraySlice<String>, currentDirectory: URL) throws(UsageError) -> Self {
        let path = { (text: String, isDirectory: Bool) in Self.url(text, isDirectory: isDirectory, in: currentDirectory) }
        switch command {
        case .initialize:
            return try initialize(rest, currentDirectory: currentDirectory)
        case .build:
            let options = try Options(rest, values: Self.buildOptions.union(["--output"]))
            _ = try options.positional(atMost: 0)
            return try .build(Self.builder(options, currentDirectory: currentDirectory), output: options.single("--output").map { path($0, false) })
        case .pack:
            let options = try Options(rest, values: Self.bundleOptions.union(["--binary", "--manifest", "--output"]))
            _ = try options.positional(atMost: 0)
            guard let binary = try options.single("--binary") else { throw UsageError("pack needs --binary") }
            guard let manifest = try options.single("--manifest") else { throw UsageError("pack needs --manifest") }
            return try .pack(
                ModulePacker(
                    binary: path(binary, false),
                    manifest: path(manifest, false),
                    contents: Self.contents(options, currentDirectory: currentDirectory)
                ),
                output: options.single("--output").map { path($0, false) }
            )
        case .verify:
            return try .verify(Self.module(Options(rest, values: ["--package-path"]), currentDirectory: currentDirectory))
        case .run:
            let options = try Options(rest, values: Self.buildOptions.union(["--app"]))
            let app = try options.single("--app").map { path($0, true) }
            if let module = try options.positional(atMost: 1).first {
                guard options.values.keys.allSatisfy({ $0 == "--app" }) else { throw UsageError("give a module or build options, not both") }
                return .run(FlowLauncher(app: app, source: .module(path(module, false))))
            }
            return try .run(FlowLauncher(app: app, source: .package(Self.builder(options, currentDirectory: currentDirectory))))
        case .install:
            let options = try Options(rest, values: ["--app", "--package-path"])
            return try .install(FlowInstallHandoff(
                app: options.single("--app").map { path($0, true) },
                module: Self.module(options, currentDirectory: currentDirectory)
            ))
        case .test:
            let options = try Options(rest, values: ["--runner", "--scenarios", "--scenario", "--package-path"], flags: ["--spec"])
            return try .test(ConformanceTest(
                spec: options.flags.contains("--spec"),
                runner: options.single("--runner").map { path($0, false) },
                scenarios: options.single("--scenarios").map { path($0, true) },
                names: options.values["--scenario"] ?? [],
                module: Self.module(options, currentDirectory: currentDirectory)
            ))
        case .checksum:
            let options = try Options(rest)
            guard !options.positionals.isEmpty else { throw UsageError("checksum needs a file") }
            return .checksum(options.positionals.map { path($0, false) })
        case .catalog:
            let options = try Options(rest, flags: ["--offline"])
            guard options.positionals.first == "lint" else { throw UsageError("catalog needs a subcommand: lint") }
            let file = try options.positional(atMost: 2).dropFirst().first ?? "community/modules.json"
            return .catalogLint(CatalogLint(file: path(file, false), offline: options.flags.contains("--offline")))
        }
    }

    private static func initialize(_ rest: ArraySlice<String>, currentDirectory: URL) throws(UsageError) -> Self {
        let options = try Options(rest, values: ["--id", "--name", "--lang", "--sdk"], flags: ["--c"])
        guard let id = try options.single("--id") else { throw UsageError("init needs --id, e.g. --id com.example.hello") }
        let given = try options.positional(atMost: 1).first
        let template = try ModuleTemplate(
            directory: given.map { url($0, isDirectory: true, in: currentDirectory) } ?? currentDirectory.standardizedFileURL,
            language: language(options),
            id: id,
            name: options.single("--name"),
            sdk: options.single("--sdk").map { url($0, isDirectory: true, in: currentDirectory) },
            givenPath: given
        )
        return .initialize(template, warning: options.flags.contains("--c") ? "--c is deprecated; use --lang c" : nil)
    }

    /// The module given, or else the project's at `--package-path` or `currentDirectory`.
    private static func module(_ options: Options, currentDirectory: URL) throws(UsageError) -> ModuleLocation {
        let project = try options.single("--package-path")
        guard let module = try options.positional(atMost: 1).first else {
            return .project(project.map { url($0, isDirectory: true, in: currentDirectory) } ?? currentDirectory.standardizedFileURL)
        }
        guard project == nil else { throw UsageError("give a module or --package-path, not both") }
        return .file(url(module, isDirectory: false, in: currentDirectory))
    }

    /// `--version`: the ABI, the SDKs `init` uses, and the capabilities this flow-module checks against, as
    /// `HostSupport.flow`.
    static var versionText: String {
        let host = HostSupport.flow
        let abi = host.abiMajors.map(String.init).joined(separator: ", ")
        return """
        flow-module (ABI \(abi), Swift SDK \(ModuleTemplate.swiftSDKVersion), Rust SDK \(ModuleTemplate.rustSDKVersion))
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

/// An invalid invocation; exits 64 (`EX_USAGE`) with the message and the command's usage.
struct UsageError: Error, Equatable, CustomStringConvertible {
    let description: String
    var command: Command?

    init(_ description: String, command: Command? = nil) {
        self.description = description
        self.command = command
    }
}
