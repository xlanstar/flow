@testable import FlowCLI
import Foundation
import Testing

@MainActor
struct CommandChannelTests {
    /// Short: `sun_path` holds 103 bytes, and the test runner's temporary directory is long.
    let path = "/tmp/flow-cli-\(getpid())-\(UInt16.random(in: .min ... .max)).sock"

    /// On a thread of its own: the client blocks until the server replies, which needs the main actor and a thread of
    /// Swift's pool, as few as the CPUs.
    private func run(_ line: String) async throws {
        let path = path
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            Thread.detachNewThread {
                continuation.resume(with: Result { try CommandClient.run(line, path: path) })
            }
        }
    }

    /// A client that sends only what the test writes to it; with no SIGPIPE.
    private func rawConnection() throws -> Int32 {
        let address = try #require(CommandChannel.address(path))
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(CommandChannel.withAddress(address) { connect(fd, $0, $1) } == 0)
        CommandChannel.configure(fd, timeout: 5)
        return fd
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

    @Test func stalledClientDoesNotDelayOthers() async throws {
        var received: [String] = []
        let server = CommandServer(path: path, lineTimeout: 60) { line in
            received.append(line)
            return nil
        }
        try server.start()
        defer { server.stop() }

        let stalled = try rawConnection()
        defer { close(stalled) }
        #expect(write(stalled, Array("seek".utf8), 4) == 4)
        let start = ContinuousClock.now
        try await run("pause")
        #expect(ContinuousClock.now - start < .seconds(1))
        #expect(received == ["pause"])
    }

    /// The deadline is for the whole line, not each read.
    @Test func cutsOffTricklingClientAtTheDeadline() async throws {
        var received: [String] = []
        let server = CommandServer(path: path, lineTimeout: 0.3) { line in
            received.append(line)
            return nil
        }
        try server.start()
        defer { server.stop() }

        let fd = try rawConnection()
        defer { close(fd) }
        let start = ContinuousClock.now
        // A byte every 50 ms until a write fails because the server closed the connection.
        let cutOff = try await Task.detached {
            for _ in 0..<100 {
                guard write(fd, [UInt8(ascii: "a")], 1) == 1 else { return true }
                try await Task.sleep(for: .milliseconds(50))
            }
            return false
        }.value
        let elapsed = ContinuousClock.now - start
        #expect(cutOff)
        #expect(elapsed > .milliseconds(250) && elapsed < .seconds(2))
        #expect(received.isEmpty)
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
