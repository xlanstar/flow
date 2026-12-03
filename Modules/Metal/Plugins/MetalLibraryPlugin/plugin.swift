import Foundation
import PackagePlugin

/// Compiles the package's `Shaders/*.metal` into `<target>.metallib` (e.g. `FlowMetal.metallib`), bundled as a resource
/// of the target; modules with shaders of their own use it too, with every package they depend on's `Shaders/Include`
/// (FlowMetal's Shader ABI) on the include path. FlowMetal's Shader ABI headers are bundled as text as well.
///
/// Why a plugin: SwiftPM's built-in `.metal` support emits a build-system warning under `swift build` and is absent from
/// the native build system; `xcrun metal` runs the same in `swift build` and Xcode.
@main
struct MetalLibraryPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        let shaders = context.package.directoryURL.appending(path: "Shaders")
        let files = try Self.files(in: shaders)
        let sources = files.filter { $0.pathExtension == "metal" }
        guard !sources.isEmpty else { return [] }
        let dependencies = Self.packages(under: context.package)
            .map { $0.directoryURL.appending(path: "Shaders/Include") }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        let includes = [shaders.appending(path: "Include")] + dependencies
        let headers = try (files + dependencies.flatMap(Self.files)).filter { $0.pathExtension == "h" }

        let work = context.pluginWorkDirectoryURL
        let output = work.appending(path: "\(target.name).metallib")
        let arguments = [
            "metal",
            "-std=metal4.0",
            "-Werror",
            // The default module cache lives outside the plugin sandbox.
            "-fmodules-cache-path=\(work.appending(path: "ModuleCache").path)",
            "-o", output.path,
        ] + includes.flatMap { ["-I", $0.path] } + sources.map(\.path)
        let compile = Command.buildCommand(
            displayName: "Compiling \(target.name).metallib",
            executable: URL(filePath: "/usr/bin/xcrun"),
            arguments: arguments,
            inputFiles: sources + headers,
            outputFiles: [output]
        )
        return [compile] + abiHeaderCommands(shaders: shaders, work: work)
    }

    /// The package's own Shader ABI (`Shaders/Include/Flow/*.h`, FlowMetal's) bundled as resources too, as `<name>.txt`:
    /// shaders compiled at run time cannot `#include` it, so the runtime prepends its text.
    private func abiHeaderCommands(shaders: URL, work: URL) -> [Command] {
        let directory = shaders.appending(path: "Include/Flow")
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        return names.filter { $0.hasSuffix(".h") }.sorted().map { name in
            let header = directory.appending(path: name)
            let copy = work.appending(path: "\(name).txt")
            return .buildCommand(
                displayName: "Bundling \(name)",
                executable: URL(filePath: "/bin/cp"),
                arguments: [header.path, copy.path],
                inputFiles: [header],
                outputFiles: [copy]
            )
        }
    }

    /// The packages `package` depends on, directly or not, each once.
    private static func packages(under package: Package) -> [Package] {
        var seen: Set<Package.ID> = []
        var result: [Package] = []
        func visit(_ package: Package) {
            for dependency in package.dependencies where seen.insert(dependency.package.id).inserted {
                result.append(dependency.package)
                visit(dependency.package)
            }
        }
        visit(package)
        return result
    }

    private static func files(in directory: URL) throws -> [URL] {
        try FileManager.default.subpathsOfDirectory(atPath: directory.path).sorted().map { directory.appending(path: $0) }
    }
}
