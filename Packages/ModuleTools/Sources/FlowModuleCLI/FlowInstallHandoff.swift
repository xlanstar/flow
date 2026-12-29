import Foundation

/// `flow-module install`: opens a `.flowmodule` in Flow, which asks the user to confirm the install
/// (docs/architecture/modules.md#installation); Flow installs nothing without it.
struct FlowInstallHandoff: Equatable {
    /// The Flow.app to open it with; the one LaunchServices knows if `nil`.
    var app: URL?
    var module: ModuleLocation

    func run() throws(ToolError) {
        let module = try module.url()
        guard FileManager.default.fileExists(atPath: module.path) else { throw ToolError("no such file: \(module.path)") }
        guard module.pathExtension.lowercased() == "flowmodule" else { throw ToolError("not a .flowmodule file: \(module.path)") }
        try Tool.run("/usr/bin/open", openArguments(module), showsOutput: true)
        print("Opened \(module.lastPathComponent) in Flow; confirm the install there.")
    }

    /// The running Flow, or a new one, gets the file as Finder would hand it over.
    func openArguments(_ module: URL) -> [String] {
        (app.map { ["-a", $0.path] } ?? ["-b", FlowLauncher.bundleIdentifier]) + [module.path]
    }
}
