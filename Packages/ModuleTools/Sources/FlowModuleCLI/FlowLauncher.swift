import FlowModuleFormat
import Foundation

/// `flow-module run`: launches Flow with a module given by `--module` (docs/cli.md#flowapp-launch-arguments) and waits until
/// Flow quits.
struct FlowLauncher: Equatable {
    enum Source: Equatable {
        /// A `.flowmodule` file, extracted for the run, or a bundle directory.
        case module(URL)
        /// Built and packed first, as `build` does.
        case package(PackageBuilder)
    }

    static let bundleIdentifier = "dev.lanstar.flow"

    /// The Flow.app to launch; the one LaunchServices knows if `nil`.
    var app: URL?
    var source: Source

    func run() throws(ToolError) {
        switch source {
        case .module(let url):
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { throw ToolError("no such file: \(url.path)") }
            if isDirectory.boolValue {
                try launch(url)
            } else {
                try ModuleVerifier.withExtracted(url) { bundle throws(ToolError) in try launch(bundle) }
            }
        case .package(let builder):
            try launch(builder.build(output: nil).bundle.url)
        }
    }

    /// `open`'s arguments for `bundle`: a new instance, since a running Flow would ignore the arguments, and waiting for
    /// it to quit, so an extracted bundle stays until then.
    func openArguments(_ bundle: URL) -> [String] {
        ["-n", "-W"] + (app.map { [$0.path] } ?? ["-b", Self.bundleIdentifier]) + ["--args", "--module", bundle.path]
    }

    private func launch(_ bundle: URL) throws(ToolError) {
        print("Running Flow with \(bundle.path); quit Flow to end.")
        try Tool.run("/usr/bin/open", openArguments(bundle), showsOutput: true)
    }
}
