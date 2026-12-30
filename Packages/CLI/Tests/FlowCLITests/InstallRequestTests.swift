import FlowCLI
import Foundation
import Testing

struct InstallRequestTests {
    @Test(arguments: ["flow://install?id=com.example.av-1", "FLOW://Install?x=1&id=com.example.av-1&url=https://example.com/a.flowmodule"])
    func readsTheID(link: String) throws {
        #expect(try InstallRequest(url: #require(URL(string: link)))?.id == "com.example.av-1")
    }

    @Test(arguments: [
        "https://install?id=com.example.av1",
        "flow://open?id=com.example.av1",
        "flow://install",
        "flow://install?id=",
        "flow://install?id=Call%20us%20now",
        "flow://install?id=../com.example.av1",
        "flow://install?id=\(String(repeating: "a", count: 256))",
    ])
    func rejects(link: String) throws {
        #expect(try InstallRequest(url: #require(URL(string: link))) == nil)
    }
}
