import Foundation

/// A temporary directory for one test, removed with the fixture.
final class TemporaryDirectory {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appending(path: "FlowModuleCLITests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    func url(_ path: String) -> URL {
        url.appending(path: path)
    }

    /// Writes `contents` to `path`, making its directory.
    @discardableResult
    func write(_ contents: String, to path: String) throws -> URL {
        let file = url(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: file, atomically: true, encoding: .utf8)
        return file
    }

    /// A manifest with `fields` over a valid one's, without the keys in `removing`.
    @discardableResult
    func writeManifest(_ fields: [String: any Sendable] = [:], removing: [String] = [], to path: String = "flowmodule.json") throws -> URL {
        let valid: [String: any Sendable] = ["id": "com.example.packed", "name": "Packed", "version": "1.2.3", "abi": 0]
        let manifest = valid.merging(fields) { $1 }.filter { !removing.contains($0.key) }
        let file = url(path)
        try JSONSerialization.data(withJSONObject: manifest).write(to: file)
        return file
    }

    /// Compiles C `source` into an arm64 dylib at `path` with clang; the linker signs it ad hoc.
    @discardableResult
    func compile(_ source: String, to path: String, arguments: [String] = []) throws -> URL {
        let output = url(path)
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sourceFile = try write(source, to: "\(UUID().uuidString).c")
        defer { try? FileManager.default.removeItem(at: sourceFile) }
        try run("/usr/bin/xcrun", ["clang", "-dynamiclib", "-arch", "arm64", "-mmacosx-version-min=26.0"] + arguments + ["-o", output.path, sourceFile.path])
        return output
    }
}

/// A module's source exporting the entry point of ABI 0, or of nothing if `entry` is false.
func moduleSource(entry: Bool = true, calling function: String? = nil) -> String {
    """
    #include <stdint.h>
    \(function.map { "int \($0)(void);" } ?? "")
    __attribute__((visibility("default"))) int32_t \(entry ? "flow_module_v0" : "other")(const void *h, void *m, void *e) {
        (void)h; (void)m; (void)e;
        return \(function.map { "\($0)()" } ?? "0");
    }
    """
}

/// What nm and dwarfdump list of a Mach-O file.
struct Symbols {
    /// Functions only crash reports name, `t` in nm.
    let localFunctions: Set<String>
    let uuid: String

    init(of file: URL) throws {
        let lines = try run("/usr/bin/nm", [file.path]).split(separator: "\n").map { $0.split(separator: " ") }
        localFunctions = Set(lines.filter { $0.count == 3 && $0[1] == "t" }.map { String($0[2]) })
        // UUID: <uuid> (arm64) <path>
        uuid = try String(run("/usr/bin/dwarfdump", ["--uuid", file.path]).split(separator: " ")[1])
    }
}

/// Runs `executable` and returns its standard output; throws its standard error if it fails.
@discardableResult
func run(_ executable: String, _ arguments: [String], in directory: URL? = nil) throws -> String {
    let process = Process()
    process.executableURL = URL(filePath: executable)
    process.arguments = arguments
    process.currentDirectoryURL = directory
    let errors = Pipe()
    process.standardError = errors
    // A file, which a tool that also fills the errors' pipe never blocks on.
    let outputFile = FileManager.default.temporaryDirectory.appending(path: "FlowModuleCLITests-\(UUID().uuidString).log")
    FileManager.default.createFile(atPath: outputFile.path, contents: nil)
    defer { try? FileManager.default.removeItem(at: outputFile) }
    process.standardOutput = try FileHandle(forWritingTo: outputFile)
    try process.run()
    let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw FixtureError(message: "\(executable) \(arguments.first ?? ""): \(message)") }
    return try String(decoding: Data(contentsOf: outputFile), as: UTF8.self)
}

struct FixtureError: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}
