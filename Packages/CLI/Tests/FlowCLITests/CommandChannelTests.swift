@testable import FlowCLI
import Foundation
import Testing

@MainActor
struct CommandChannelTests {
    /// Short: `sun_path` holds 103 bytes, and the test runner's temporary directory is long.
    let path = "/tmp/flow-cli-\(getpid())-\(UInt16.random(in: .min ... .max)).sock"

    /// Off the main actor, which the server's handler needs while the client blocks.
    private func run(_ line: String) async throws {
        let path = path
        try await Task.detached { try CommandClient.run(line, path: path) }.value
    }

    @Test func runsCommandsAndReportsErrors() async throws {
        var received: [String] = []
        let server = CommandServer(path: path) { line in
            received.append(line)
            return line == "fail" ? "unknown command: fail" : nil
        }
        try server.start()
        defer { server.stop() }

        try await run("seek 10")
        await #expect(throws: CommandClientError.failed("unknown command: fail")) { try await run("fail") }
        #expect(received == ["seek 10", "fail"])
    }

    /// A longer line gets an error instead of a closed connection; a reply may be longer, as it can quote the line.
    @Test func repliesToTooLongLines() async throws {
        var received: [Int] = []
        let server = CommandServer(path: path) { line in
            received.append(line.utf8.count)
            return "invalid arguments: " + line
        }
        try server.start()
        defer { server.stop() }

        let longest = String(repeating: "a", count: CommandChannel.maximumLength)
        await #expect(throws: CommandClientError.failed("invalid arguments: " + longest)) { try await run(longest) }
        await #expect(throws: CommandClientError.failed("command too long")) { try await run(longest + "a") }
        // Within the socket buffer: the server closes without reading the rest.
        await #expect(throws: CommandClientError.failed("command too long")) { try await run(longest + String(repeating: "a", count: 1000)) }
        #expect(received == [CommandChannel.maximumLength])
    }

    @Test func notRunningWithoutAServer() async throws {
        await #expect(throws: CommandClientError.notRunning) { try await run("pause") }
        let server = CommandServer(path: path) { _ in nil }
        try server.start()
        server.stop()
        #expect(!FileManager.default.fileExists(atPath: path))
        await #expect(throws: CommandClientError.notRunning) { try await run("pause") }
    }

    @Test func newestServerTakesOver() async throws {
        let old = CommandServer(path: path) { _ in "old" }
        try old.start()
        let new = CommandServer(path: path) { _ in nil }
        try new.start()
        defer { new.stop() }
        // The old server leaves the newer one's socket in place.
        old.stop()
        try await run("pause")
    }

    @Test func socketPathIsInTheUsersTemporaryDirectory() {
        #expect(CommandChannel.socketPath.hasSuffix("/T/dev.lanstar.flow.sock"))
        #expect(CommandChannel.address(CommandChannel.socketPath) != nil)
        #expect(CommandChannel.address("/" + String(repeating: "a", count: 200)) == nil)
    }
}
