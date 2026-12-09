import Foundation

/// A `.flowmodule` bundle in a temporary directory, built from C with clang and signed ad hoc as authors' tools do;
/// removed with the fixture.
final class ModuleFixture {
    let root: URL

    static let manifest: [String: any Sendable] = ["id": "com.example.fixture", "name": "Fixture", "version": "1.0.0", "abi": 0]

    /// `Contents/MacOS/Module.dylib` exporting `flow_module_v<entryABI>`, and a manifest.
    init(manifest: [String: any Sendable] = ModuleFixture.manifest, entryABI: Int = 0, compilerArguments: [String] = []) throws {
        root = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).flowmodule", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root.appending(path: "Contents/Resources"), withIntermediateDirectories: true)
        try write(manifest: manifest)
        try compile(Self.module(entryABI: entryABI), to: "Contents/MacOS/Module.dylib", arguments: compilerArguments)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    /// The module's source: the entry point and a marker string to find in the binary.
    static func module(entryABI: Int, calling function: String? = nil) -> String {
        """
        #include <stdint.h>
        \(function.map { "int \($0)(void);" } ?? "")
        __attribute__((visibility("default"))) const char flow_fixture_marker[] = "FLOWMARKER";
        __attribute__((visibility("default"))) int32_t flow_module_v\(entryABI)(const void *host, void *module, void *error) {
            (void)host; (void)module; (void)error;
            return \(function.map { "\($0)()" } ?? "0");
        }
        """
    }

    func write(manifest: [String: any Sendable]) throws {
        try JSONSerialization.data(withJSONObject: manifest).write(to: root.appending(path: "Contents/flowmodule.json"))
    }

    /// Compiles `source` into a dylib at `path` in the bundle and signs it ad hoc. `-install_name` and `-arch` in
    /// `arguments` override the defaults.
    func compile(_ source: String, to path: String, arguments: [String] = []) throws {
        let output = root.appending(path: path)
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sourceFile = root.appending(path: "\(UUID().uuidString).c")
        try source.write(to: sourceFile, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: sourceFile) }
        var defaults = ["-arch", "arm64", "-install_name", "@rpath/\(output.lastPathComponent)"]
        if arguments.contains("-arch") { defaults.removeFirst(2) }
        if arguments.contains("-install_name") { defaults.removeLast(2) }
        try Self.run("clang", ["-dynamiclib", "-mmacosx-version-min=26.0"] + defaults + arguments + ["-o", output.path, sourceFile.path])
        try Self.run("codesign", ["--force", "--sign", "-", output.path])
    }

    func url(_ path: String) -> URL {
        root.appending(path: path)
    }

    /// Runs `tool` through xcrun; throws its standard error if it fails.
    static func run(_ tool: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/xcrun")
        process.arguments = [tool] + arguments
        let errors = Pipe()
        process.standardError = errors
        try process.run()
        let output = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw FixtureError(message: "\(tool): \(output)") }
    }

    /// The arm64 UUID `dwarfdump` reads from `file`: `UUID: <uuid> (arm64) <path>`.
    static func uuid(of file: URL) throws -> UUID? {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/xcrun")
        process.arguments = ["dwarfdump", "--uuid", "--arch", "arm64", file.path]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return text.split(separator: " ").dropFirst().first.flatMap { UUID(uuidString: String($0)) }
    }
}

struct FixtureError: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}
