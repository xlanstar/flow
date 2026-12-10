import Foundation

/// `flow-module test`: runs the conformance scenarios against a module with `flow-module-conformance`, which loads it
/// through Flow's loader and is released with `flow-module` (docs/architecture/modules.md#sdk).
struct ConformanceTest: Equatable {
    static let runnerName = "flow-module-conformance"

    /// SPEC.md's scenarios instead of those any module passes.
    var spec = false
    /// `flow-module-conformance`; the one next to this tool, else the one in PATH, if `nil`.
    var runner: URL?
    /// The runner's own if `nil`.
    var scenarios: URL?
    /// Only these scenarios, if any.
    var names: [String] = []
    var module: ModuleLocation

    func runnerArguments(_ module: URL) -> [String] {
        (spec ? ["--spec"] : []) + (scenarios.map { ["--scenarios", $0.path] } ?? []) + names.flatMap { ["--scenario", $0] } + [module.path]
    }

    /// Runs the runner, its output shown as it comes; throws if a scenario failed.
    func run(
        toolDirectory: URL? = Bundle.main.executableURL?.deletingLastPathComponent(),
        path: String = ProcessInfo.processInfo.environment["PATH"] ?? ""
    ) throws(ToolError) {
        let module = try module.url()
        let directories = (toolDirectory.map { [$0] } ?? []) + path.split(separator: ":").map { URL(filePath: String($0), directoryHint: .isDirectory) }
        let found = directories.lazy.map { $0.appending(path: Self.runnerName) }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
        guard let runner = runner ?? found else {
            throw ToolError("\(Self.runnerName) is neither next to flow-module nor in PATH: reinstall flow-module, or pass --runner")
        }
        let process = Process()
        process.executableURL = runner
        process.arguments = runnerArguments(module)
        do {
            try process.run()
        } catch {
            throw ToolError("cannot run \(runner.path): \(error.localizedDescription)")
        }
        process.waitUntilExit()
        guard process.terminationReason == .exit else { throw ToolError("\(Self.runnerName) crashed (signal \(process.terminationStatus))") }
        // 1: a scenario failed, which the runner printed.
        let status = process.terminationStatus
        guard status == 0 else { throw ToolError(status == 1 ? "the module failed the checks above" : "\(Self.runnerName) exited with \(status)") }
    }
}
