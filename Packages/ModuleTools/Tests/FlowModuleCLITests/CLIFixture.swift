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

/// Runs `executable`; throws its standard error if it fails.
func run(_ executable: String, _ arguments: [String], in directory: URL? = nil) throws {
    let process = Process()
    process.executableURL = URL(filePath: executable)
    process.arguments = arguments
    process.currentDirectoryURL = directory
    let errors = Pipe()
    process.standardError = errors
    process.standardOutput = FileHandle.nullDevice
    try process.run()
    let output = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw FixtureError(message: "\(executable) \(arguments.first ?? ""): \(output)") }
}

struct FixtureError: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

/// A zip of empty `entries` written by hand, for archives no tool writes; `madeBy` is the zipper's system (3: Unix).
func handMadeZip(_ entries: [(name: String, isSymbolicLink: Bool)], madeBy: Int = 3) -> Data {
    var local = Data()
    var central = Data()
    func append16(_ value: Int, to data: inout Data) { data.append(contentsOf: [UInt8(value & 0xFF), UInt8(value >> 8 & 0xFF)]) }
    func append32(_ value: Int, to data: inout Data) {
        append16(value & 0xFFFF, to: &data)
        append16(value >> 16 & 0xFFFF, to: &data)
    }
    for entry in entries {
        let name = Data(entry.name.utf8)
        let offset = local.count
        append32(0x0403_4B50, to: &local)
        for value in [20, 0, 0, 0, 0] { append16(value, to: &local) }
        for _ in 0..<3 { append32(0, to: &local) }
        append16(name.count, to: &local)
        append16(0, to: &local)
        local.append(name)

        append32(0x0201_4B50, to: &central)
        for value in [madeBy << 8 | 20, 20, 0, 0, 0, 0] { append16(value, to: &central) }
        for _ in 0..<3 { append32(0, to: &central) }
        for value in [name.count, 0, 0, 0, 0] { append16(value, to: &central) }
        append32((entry.isSymbolicLink ? 0o120755 : 0o100644) << 16, to: &central)
        append32(offset, to: &central)
        central.append(name)
    }
    var end = Data()
    append32(0x0605_4B50, to: &end)
    for value in [0, 0, entries.count, entries.count] { append16(value, to: &end) }
    append32(central.count, to: &end)
    append32(local.count, to: &end)
    append16(0, to: &end)
    return local + central + end
}
