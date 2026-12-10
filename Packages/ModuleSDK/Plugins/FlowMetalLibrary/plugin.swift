import Foundation
import PackagePlugin

/// Compiles the target's `Shaders/*.metal` into `<target>.metallib`, a resource of the target, with the `Shaders/Include`
/// of the target, its package, and the packages it depends on (the SDK's: the Shader ABI) on the include path.
/// `flow-module build` copies it into the `.flowmodule`'s `Contents/Resources/`; tests find it in the target's resource
/// bundle.
///
/// Why `xcrun metal` and not SwiftPM's own `.metal` support: that one warns under `swift build` and builds no metallib of
/// a known name. No `-Werror`, unlike Flow's own: a newer compiler's warnings must not break published modules.
@main
struct FlowMetalLibrary: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        let shaders = target.directoryURL.appending(path: "Shaders")
        let files = try Self.files(in: shaders)
        let sources = files.filter { $0.pathExtension == "metal" }
        guard !sources.isEmpty else { return [] }
        let packages = ([context.package] + Self.packages(under: context.package))
            .map { $0.directoryURL.appending(path: "Shaders/Include") }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        let includes = [shaders.appending(path: "Include")] + packages
        let headers = try (files + packages.flatMap(Self.files)).filter { $0.pathExtension == "h" }

        let work = context.pluginWorkDirectoryURL
        let output = work.appending(path: "\(target.name).metallib")
        let arguments = [
            "-c",
            // Without Xcode's Metal Toolchain, xcrun's own error names no fix.
            """
            xcrun -f metal >/dev/null 2>&1 || {
                echo "error: Display Graph shaders need Xcode's Metal Toolchain: xcodebuild -downloadComponent MetalToolchain" >&2
                exit 1
            }
            exec xcrun metal "$@"
            """,
            "metal",
            "-std=metal4.0",
            // The default module cache lives outside the plugin sandbox.
            "-fmodules-cache-path=\(work.appending(path: "ModuleCache").path)",
            "-o", output.path,
        ] + includes.flatMap { ["-I", $0.path] } + sources.map(\.path)
        return [
            .buildCommand(
                displayName: "Compiling \(target.name).metallib",
                executable: URL(filePath: "/bin/sh"),
                arguments: arguments,
                inputFiles: sources + headers,
                outputFiles: [output]
            ),
        ]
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
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.subpathsOfDirectory(atPath: directory.path).sorted().map { directory.appending(path: $0) }
    }
}
