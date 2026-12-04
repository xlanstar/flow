@testable import FlowCLITool
import FlowCLI
import Foundation
import Testing

struct InvocationTests {
    let cwd = URL(filePath: "/Users/me/Movies", directoryHint: .isDirectory)

    private func invocation(_ arguments: String...) throws(UsageError) -> Invocation {
        try Invocation(arguments: arguments, currentDirectory: cwd)
    }

    @Test func opensARelativePath() throws {
        #expect(try invocation("show/../clip.mkv") == .open(OpenRequest(media: URL(filePath: "/Users/me/Movies/clip.mkv"))))
    }

    @Test func keepsAbsolutePathsAndURLs() throws {
        #expect(try invocation("/tmp/a b.mp4") == .open(OpenRequest(media: URL(filePath: "/tmp/a b.mp4"))))
        let url = try #require(URL(string: "https://example.com/a.mp4"))
        #expect(try invocation("https://example.com/a.mp4") == .open(OpenRequest(media: url)))
    }

    @Test func expandsTilde() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.appending(path: "a.mkv")
        #expect(try invocation("~/a.mkv") == .open(OpenRequest(media: home.standardizedFileURL)))
    }

    @Test func readsOptionsBeforeAndAfterTheFile() throws {
        let expected = Invocation.open(OpenRequest(media: URL(filePath: "/a.mkv"), start: 75, paused: true, fullScreen: true))
        #expect(try invocation("--start=1:15", "--pause", "/a.mkv", "--fullscreen") == expected)
        #expect(try invocation("--fullscreen", "--start", "75", "--pause", "/a.mkv") == expected)
    }

    @Test func doubleDashEndsOptions() throws {
        #expect(try invocation("--", "--pause") == .open(OpenRequest(media: URL(filePath: "/Users/me/Movies/--pause"))))
    }

    @Test func command() throws {
        #expect(try invocation("--command", "seek", "-10") == .command("seek -10"))
        #expect(try invocation("-c", "add audio.volume -5") == .command("add audio.volume -5"))
        #expect(try invocation("-c", "pause", "--help") == .command("pause --help"))
        #expect(try invocation("-c", "seek\t-10\n") == .command("seek\t-10"))
    }

    /// Flow reads up to the first line break and at most `CommandClient.maximumLength` bytes.
    @Test func commandFitsOneLine() throws {
        let longest = "add " + String(repeating: "a", count: CommandClient.maximumLength - 4)
        #expect(try invocation("-c", longest) == .command(longest))
        #expect(throws: UsageError("--command is longer than 4096 bytes")) { try invocation("-c", longest + "a") }
        // Bytes, not characters.
        #expect(throws: UsageError("--command is longer than 4096 bytes")) { try invocation("-c", "add " + String(repeating: "é", count: 2047)) }
    }

    @Test func help() throws {
        #expect(try invocation("/a.mkv", "-h") == .help)
        #expect(try invocation("--help") == .help)
    }

    @Test(arguments: [
        ([], "no file or URL"),
        (["a.mkv", "b.mkv"], "one file or URL at a time"),
        (["--loop", "a.mkv"], "unknown option: --loop"),
        (["--pause=yes", "a.mkv"], "--pause takes no value"),
        (["a.mkv", "--start"], "--start needs a time"),
        (["--start=", "a.mkv"], "invalid time: "),
        (["--command"], "--command needs a command"),
        (["-c", " "], "--command needs a command"),
        (["-c", "\n"], "--command needs a command"),
        (["-c", "pause\nstop"], "--command must be one line without control characters"),
        (["-c", "pause", "\r\nstop"], "--command must be one line without control characters"),
        (["-c", "seek\u{0}10"], "--command must be one line without control characters"),
        (["-c", "cycle\u{1B}[A"], "--command must be one line without control characters"),
        (["a.mkv", "-c", "pause"], "--command must come first"),
    ])
    func rejects(arguments: [String], message: String) {
        #expect(throws: UsageError(message)) { try Invocation(arguments: arguments, currentDirectory: cwd) }
    }

    @Test(arguments: [
        ("90", 90.0), ("90.5", 90.5), ("1:30", 90), ("01:02:03.5", 3723.5), ("0", 0), ("2:", nil), ("-5", nil),
        ("inf", nil), ("1:2:3:4", nil), ("a:10", nil), ("0x10", nil), (".", nil),
    ])
    func parsesTimes(text: String, seconds: Double?) {
        #expect((try? Invocation.seconds(text)) == seconds)
    }
}
