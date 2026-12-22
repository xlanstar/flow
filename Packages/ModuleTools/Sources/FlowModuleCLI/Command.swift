import Foundation

/// A command of `flow-module`, and its help (docs/architecture/modules.md#sdk).
enum Command: String, CaseIterable {
    case initialize = "init"
    case build
    case run
    case verify
    case test
    case install
    case pack
    case checksum
    case catalog

    static let usage = """
    Usage: flow-module <command> [<options>]
           flow-module help <command>
           flow-module --version

    Creates, builds, packs, and checks third-party Flow modules (.flowmodule).

    Commands:
    \(allCases.map { "  \($0.rawValue.padding(toLength: 10, withPad: " ", startingAt: 0))\($0.summary)" }.joined(separator: "\n"))

    flow-module help <command> shows its options.
    """

    var summary: String {
        switch self {
        case .initialize: "Create a module project"
        case .build: "Build the project and pack it into a .flowmodule"
        case .run: "Build the project, then open a new Flow with it"
        case .verify: "Check a module as Flow does when installing it"
        case .test: "Check a module through Flow's loader"
        case .install: "Open a module in Flow, which asks you to confirm installing it"
        case .pack: "Pack a module built otherwise"
        case .checksum: "Print SHA-256 checksums"
        case .catalog: "Check the Community Modules list and the modules it lists"
        }
    }

    /// The command's arguments, as `Usage:` shows them.
    var synopsis: String {
        let arguments = switch self {
        case .initialize: "--id <id> [--lang swift|c|cpp|rust] [--name <name>] [--sdk <dir>] [<dir>]"
        case .build: "[--package-path <dir>] [--product <name>] [<bundle options>] [--output <file>]"
        case .run: "[--app <Flow.app>] [<file.flowmodule|bundle> | --package-path <dir> [--product <name>] [<bundle options>]]"
        case .verify: "[--package-path <dir> | <file.flowmodule|bundle>]"
        case .test: "[--runner <path>] [--package-path <dir> | <file.flowmodule|bundle>]"
        case .install: "[--app <Flow.app>] [--package-path <dir> | <file.flowmodule>]"
        case .pack: "--binary <dylib> --manifest <file> [<bundle options>] [--output <file>]"
        case .checksum: "<file>..."
        case .catalog: "lint [--offline] [<file>]"
        }
        return "flow-module \(rawValue) \(arguments)"
    }

    /// `flow-module help <command>`.
    var help: String {
        "Usage: \(synopsis)\n\n\(details)"
    }

    private static let bundleOptions = """
      --resources <dir>      Copy into Contents/Resources
      --framework <dylib>    Copy into Contents/Frameworks, repeatable; load it from @loader_path/../Frameworks/
    """

    private static let projectModule = """
    Without a module, the project's .build/flow-module/<id>-<version>.flowmodule (flow-module build writes it).

      --package-path <dir>   The project (default: .)
    """

    private var details: String {
        switch self {
        case .initialize:
            """
            Creates a module project named after <dir> (default: .), with its flowmodule.json.

              --id <id>              The module's id: reverse DNS, e.g. com.example.hello
              --lang <language>      swift: SwiftPM with FlowModuleSDK (default); rust: Cargo with the flow-module-sdk crate;
                                     c: SwiftPM with flow_module.h; cpp: CMake with flow_module.h
              --name <name>          The name Flow shows (default: <dir>'s words, capitalized)
              --sdk <dir>            Use the SDK of the Flow checkout at <dir> instead of the released one
            """
        case .build:
            """
            Builds the project's dynamic library for arm64 in release with SwiftPM, Cargo, or CMake (by its Package.swift,
            Cargo.toml, or CMakeLists.txt), compiles Shaders/*.metal of Cargo and CMake projects, and packs them with its
            flowmodule.json and LICENSE (or LICENSE.txt, LICENSE.md) into .build/flow-module/<id>-<version>.flowmodule,
            replacing those of other versions.

            The packed library has no local symbols: <id>-<version>.dSYM next to it keeps them, to symbolicate crash reports.

              --package-path <dir>   The project (default: .)
              --product <name>       The dynamic library, if the project has several
              --output <file>        Where to write the .flowmodule
            \(Self.bundleOptions)

            Packing signs the dylibs ad hoc (codesign -s -) and checks the result as verify does.
            """
        case .run:
            """
            Builds the project as build does, unless a module is given, then launches a new Flow with it (--module) and waits
            until Flow quits.

              --app <Flow.app>       The Flow to launch (default: the one Launch Services knows)
            """
        case .verify:
            """
            Checks a module as Flow of this version does when installing it, and warns if it carries no LICENSE.

            \(Self.projectModule)
            """
        case .test:
            """
            Loads the module through Flow's loader, each check in a process of its own, and runs the checks every module
            passes: it activates, Flow refuses none of its registrations, it registers the same when activated again, it
            releases everything once retired, and its Metal 4 nodes prepare and encode a frame.

            \(Self.projectModule)
              --runner <path>        flow-module-conformance (default: next to flow-module, else in PATH)

            For SDK authors:
              --spec                 Run SDK/conformance/SPEC.md's scenarios instead, against an SDK's example module
              --scenarios <dir>      Run the scenarios in <dir> instead of those built in
              --scenario <name>      Run only this scenario; repeatable
            """
        case .install:
            """
            Opens a .flowmodule in Flow, which asks you to confirm installing it.

            \(Self.projectModule)
              --app <Flow.app>       The Flow to open it with (default: the one Launch Services knows)
            """
        case .pack:
            """
            Packs a module built otherwise into ./<id>-<version>.flowmodule.

              --binary <dylib>       The module's dynamic library
              --manifest <file>      Its flowmodule.json
              --output <file>        Where to write the .flowmodule
            \(Self.bundleOptions)

            Packing signs the dylibs ad hoc (codesign -s -) and checks the result as verify does.
            """
        case .checksum:
            "Prints the SHA-256 checksum of each file."
        case .catalog:
            """
            lint: checks the Community Modules list <file> (default: community/modules.json), then downloads each module it
            lists, checks its SHA-256, checks it as verify does, that it carries its LICENSE, and compares its
            flowmodule.json with the entry.

              --offline              Check the list only
            """
        }
    }
}
