@testable import FlowModuleCLI
import Foundation
import Testing

struct ToolTests {
    @Test func returnsTheOutputOrThrowsTheErrors() throws {
        #expect(try Tool.run("/bin/echo", ["out"]) == "out\n")
        #expect(throws: ToolError("sh failed (3): broken")) { try Tool.run("/bin/sh", ["-c", "echo broken >&2; exit 3"]) }
    }

    /// In the given order whichever ends first; the first failure in that order.
    @Test func runsConcurrently() throws {
        let outputs = try Tool.runConcurrently([("/bin/sh", ["-c", "sleep 0.2; echo first"]), ("/bin/echo", ["second"])])
        #expect(outputs == ["first\n", "second\n"])
        #expect(throws: ToolError("sh failed (1): one")) {
            try Tool.runConcurrently([("/bin/echo", ["ok"]), ("/bin/sh", ["-c", "echo one >&2; exit 1"]), ("/bin/sh", ["-c", "echo two >&2; exit 2"])])
        }
    }
}
