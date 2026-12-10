import Foundation

/// `flow-module test`: runs the conformance scenarios against a module with `flow-module-conformance`, which loads it
/// through Flow's loader and is built from a Flow checkout (docs/architecture/modules.md#sdk).
struct ConformanceTest: Equatable {
    static let runnerName = "flow-module-conformance"

    /// SPEC.md's scenarios instead of those any module passes.
    var spec = false
    /// `flow-module-conformance`; the one next to this tool, else the one in PATH, if `nil`.
    var runner: URL?
    /// The runner's default (its checkout's `SDK/conformance/scenarios`) if `nil`.
    var scenarios: URL?
    /// Only these scenarios, if any.
    var names: [String] = []
    /// A `.flowmodule` file or a bundle directory.
    var module: URL

    var runnerArguments: [String] {
        (spec ? ["--spec"] : []) + (scenarios.map { ["--scenarios", $0.path] } ?? []) + names.flatMap { ["--scenario", $0] } + [module.path]
    }

    /// Runs the runner, its output shown as it comes; throws if a scenario failed.
    func run(toolDirectory: URL? = Bundle.main.executableURL?.deletingLastPathComponent()) throws(ToolError) {
        let process = Process()
        let sibling = toolDirectory?.appending(path: Self.runnerName)
        if let runner = runner ?? sibling.flatMap({ FileManager.default.isExecutableFile(atPath: $0.path) ? $0 : nil }) {
            process.executableURL = runner
            process.arguments = runnerArguments
        } else {
            process.executableURL = URL(filePath: "/usr/bin/env")
            process.arguments = [Self.runnerName] + runnerArguments
        }
        do {
            try process.run()
        } catch {
            throw ToolError("\(Self.runnerName): \(error.localizedDescription)")
        }
        process.waitUntilExit()
        guard process.terminationReason == .exit else { throw ToolError("\(Self.runnerName) crashed (signal \(process.terminationStatus))") }
        switch process.terminationStatus {
        case 0:
            return
        case 127 where runner == nil:
            throw ToolError("""
            \(Self.runnerName) not found: build it in a Flow checkout with \
            swift build --package-path Modules/External --product \(Self.runnerName), and pass it with --runner
            """)
        case let status:
            throw ToolError("\(Self.runnerName) exited with \(status)")
        }
    }
}
