import FlowModuleFormat
import Foundation
import Synchronization

/// A failure to report and exit 1 with.
struct ToolError: Error, Equatable, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

/// The command line tools `flow-module` runs.
enum Tool {
    /// Runs `executable` and returns its standard output; throws with its standard error if it fails. `showsOutput`
    /// passes both to standard error instead, for long tasks such as `swift build`, so that standard output stays the
    /// result (the archive's path); `failure` then says what failed, the tool's errors being above it.
    @discardableResult
    static func run(_ executable: String, _ arguments: [String], showsOutput: Bool = false, failure: String? = nil) throws(ToolError) -> String {
        let name = URL(filePath: executable).lastPathComponent
        let process = Process()
        // Through env so `swift` is the one in PATH, as when the author runs it; system tools are given by path.
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = [executable] + arguments
        let output = Pipe()
        // A file, not a pipe: a tool blocked writing to a full pipe that is not being read would never exit.
        let errorFile = FileManager.default.temporaryDirectory.appending(path: "flow-module-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: errorFile) }
        var result = Data()
        do {
            if showsOutput {
                process.standardOutput = FileHandle.standardError
            } else {
                FileManager.default.createFile(atPath: errorFile.path, contents: nil)
                process.standardOutput = output
                process.standardError = try FileHandle(forWritingTo: errorFile)
            }
            try process.runToExit { if !showsOutput { result = output.fileHandleForReading.readDataToEndOfFile() } }
        } catch {
            throw ToolError("cannot run \(name): \(error.localizedDescription)")
        }
        guard process.terminationStatus == 0 else {
            if let failure { throw ToolError("\(failure); see the errors above") }
            let message = (try? String(contentsOf: errorFile, encoding: .utf8)) ?? ""
            let detail = message.trimmingCharacters(in: .whitespacesAndNewlines)
            throw ToolError("\(name) failed (\(process.terminationStatus))\(detail.isEmpty ? "" : ": \(detail)")")
        }
        return String(decoding: result, as: UTF8.self)
    }

    /// Prints `message` to standard error as a warning, which does not fail the command.
    static func warn(_ message: String) {
        FileHandle.standardError.write(Data("flow-module: warning: \(message)\n".utf8))
    }

    /// Runs each `(executable, arguments)` as `run` does, all at once; returns their standard outputs in order, or throws
    /// the first one's error.
    static func runConcurrently(_ commands: [(String, [String])]) throws(ToolError) -> [String] {
        let results = Mutex([Result<String, ToolError>](repeating: .success(""), count: commands.count))
        DispatchQueue.concurrentPerform(iterations: commands.count) { index in
            let result = Result { () throws(ToolError) in try run(commands[index].0, commands[index].1) }
            results.withLock { $0[index] = result }
        }
        return try results.withLock { $0 }.map { result throws(ToolError) in try result.get() }
    }
}
