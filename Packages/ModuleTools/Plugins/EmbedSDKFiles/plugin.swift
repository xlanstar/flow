import Foundation
import PackagePlugin

/// Embeds what a tool writes or reads as `SDKFiles`, so that it stays one executable: into `flow-module`, the templates
/// in this checkout's `SDK/` and the Shader ABI headers (`Modules/Metal/Shaders/Include`) for the shaders of projects
/// SwiftPM does not build; into `flow-module-conformance`, the conformance scenarios.
@main
struct EmbedSDKFiles: BuildToolPlugin {
    /// `SDKFiles`' properties and their directories, relative to the checkout, by target.
    static let directories = [
        "FlowModuleCLI": [
            ("swiftTemplate", "SDK/swift-template"),
            ("cTemplate", "SDK/c/template"),
            ("rustTemplate", "SDK/rust/template"),
            ("cppTemplate", "SDK/cpp/template"),
            ("shaderInclude", "Modules/Metal/Shaders/Include"),
        ],
        "FlowModuleConformance": [("conformanceScenarios", "SDK/conformance/scenarios")],
    ]

    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        // Both packages are two levels below the checkout.
        let checkout = context.package.directoryURL.appending(path: "../..").standardizedFileURL
        var arguments: [String] = []
        var inputs: [URL] = []
        for (name, path) in Self.directories[target.name] ?? [] {
            let directory = checkout.appending(path: path, directoryHint: .isDirectory)
            let files = Self.files(in: directory)
            arguments += ["--embed", name, directory.path] + files
            inputs += files.map { directory.appending(path: $0) }
        }
        let output = context.pluginWorkDirectoryURL.appending(path: "SDKFiles.swift")
        return try [
            .buildCommand(
                displayName: "Embedding SDK files",
                executable: context.tool(named: "EmbedFiles").url,
                arguments: [output.path] + arguments,
                inputFiles: inputs,
                outputFiles: [output]
            ),
        ]
    }

    /// The paths of the files in `directory` but `.DS_Store`, and the root entries its `.gitignore` lists as `/<name>` and
    /// `Cargo.lock`: what building a template where it is (as an editor does) leaves.
    private static func files(in directory: URL) -> [String] {
        let gitignore = (try? String(contentsOf: directory.appending(path: ".gitignore"), encoding: .utf8)) ?? ""
        let ignored = Set(gitignore.split(separator: "\n").filter { $0.hasPrefix("/") }.map { String($0.dropFirst()) } + ["Cargo.lock"])
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey]
        guard let items = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: Array(keys)) else { return [] }
        var files: [String] = []
        for case let item as URL in items {
            let path = String(item.standardizedFileURL.path.dropFirst(directory.standardizedFileURL.path.count + 1))
            let values = try? item.resourceValues(forKeys: keys)
            if items.level == 1, ignored.contains(path) {
                // Only for a directory: after a file, it would skip the next directory's.
                if values?.isDirectory == true { items.skipDescendants() }
            } else if item.lastPathComponent != ".DS_Store", values?.isRegularFile == true {
                files.append(path)
            }
        }
        return files.sorted()
    }
}
