@testable import FlowModuleCLI
import Foundation
import Testing

struct ToolTests {
    @Test func returnsTheOutputOrThrowsTheErrors() throws {
        #expect(try Tool.run("/bin/echo", ["out"]) == "out\n")
        #expect(throws: ToolError("sh failed (3): broken")) { try Tool.run("/bin/sh", ["-c", "echo broken >&2; exit 3"]) }
    }
}
