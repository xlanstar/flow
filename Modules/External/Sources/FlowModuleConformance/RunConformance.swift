import FlowModuleFormat
import Foundation

let usage = """
Usage: flow-module-conformance [--spec] [--scenarios <dir>] [--scenario <name>]... <file.flowmodule|bundle>

Runs the conformance scenarios (default: this checkout's SDK/conformance/scenarios) against a module through Flow's
loader, each on a fresh copy of the module: those any module passes, or with --spec those of a module that implements
SDK/conformance/SPEC.md; --scenario runs the ones named, of either.
"""

/// flow-module-conformance with `arguments`: runs SDK/conformance/scenarios, general or SPEC.md's, against a module
/// through Flow's loader, and prints each outcome. Returns 0 when no scenario failed,
/// `EX_USAGE` for an invalid invocation, 1 otherwise.
@MainActor
func runConformance(_ arguments: [String]) async -> Int32 {
    let options: ConformanceOptions
    do {
        guard let parsed = try ConformanceOptions(arguments) else {
            print(usage)
            return 0
        }
        options = parsed
    } catch {
        return failure(error.message, status: EX_USAGE)
    }
    var scenarios: [(name: String, scenario: Scenario)]
    do {
        scenarios = try Scenario.all(in: options.directory)
    } catch {
        return failure("scenarios in \(options.directory.path): \(error)", status: 1)
    }
    if let unknown = options.names.first(where: { name in !scenarios.contains { $0.name == name } }) {
        return failure("no scenario \(unknown)", status: EX_USAGE)
    }
    if options.names.isEmpty {
        scenarios.removeAll { ($0.scenario.spec ?? false) != options.spec }
    } else {
        scenarios.removeAll { !options.names.contains($0.name) }
    }

    let module = options.module
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: module.path, isDirectory: &isDirectory) else {
        return failure("no such file: \(module.path)", status: 1)
    }
    var bundle = module
    if !isDirectory.boolValue {
        bundle = FileManager.default.temporaryDirectory.appending(path: "conformance-module-\(UUID().uuidString)", directoryHint: .isDirectory)
    }
    // Also when the module is invalid.
    defer { if !isDirectory.boolValue { try? FileManager.default.removeItem(at: bundle) } }
    do {
        if !isDirectory.boolValue { try ModuleArchive.extract(module, to: bundle) }
        try ModuleBundle(at: bundle).validate(for: .flow)
    } catch {
        return failure("\(module.lastPathComponent): \(error)", status: 1)
    }
    return await run(scenarios, on: bundle)
}

/// Runs and prints each scenario; 0 when none failed, else 1.
@MainActor
private func run(_ scenarios: [(name: String, scenario: Scenario)], on bundle: URL) async -> Int32 {
    let runner = ScenarioRunner(bundle: bundle)
    var failures = 0
    for (name, scenario) in scenarios {
        switch await runner.run(scenario) {
        case .passed:
            print("ok    \(name)")
        case .skipped(let reason):
            print("skip  \(name): \(reason)")
        case .failed(let reason):
            failures += 1
            print("FAIL  \(name): \(scenario.summary)\n      \(reason)")
        }
    }
    let count = scenarios.count == 1 ? "1 scenario" : "\(scenarios.count) scenarios"
    print(failures == 0 ? "\(count), none failed" : "\(count), \(failures) failed")
    return failures == 0 ? 0 : 1
}

/// The command line of flow-module-conformance.
private struct ConformanceOptions {
    var directory = Scenario.checkout
    var spec = false
    var names: [String] = []
    var module: URL

    /// `nil` for `--help`.
    init?(_ arguments: [String]) throws(ConformanceUsageError) {
        var arguments = arguments[...]
        var module: URL?
        while let argument = arguments.popFirst() {
            switch argument {
            case "-h", "--help":
                return nil
            case "--spec":
                spec = true
            case "--scenarios", "--scenario":
                guard let value = arguments.popFirst() else { throw ConformanceUsageError("\(argument) needs a value") }
                if argument == "--scenarios" {
                    directory = URL(filePath: value, directoryHint: .isDirectory)
                } else {
                    names.append(value)
                }
            default:
                guard module == nil, !argument.hasPrefix("-") else { throw ConformanceUsageError("unexpected argument: \(argument)") }
                module = URL(filePath: argument)
            }
        }
        guard let module else { throw ConformanceUsageError("give a module") }
        self.module = module
    }
}

private struct ConformanceUsageError: Error {
    let message: String

    init(_ reason: String) {
        message = "\(reason)\n\n\(usage)"
    }
}

private func failure(_ message: String, status: Int32) -> Int32 {
    FileHandle.standardError.write(Data("flow-module-conformance: \(message)\n".utf8))
    return status
}
