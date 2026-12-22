import FlowModuleFormat
import Foundation
import Testing

struct ModuleCatalogTests {
    private let valid: [String: any Sendable] = [
        "id": "com.example.av1", "name": "AV1", "description": "Decodes AV1.", "version": "1.0.0", "abi": 0,
        "url": "https://github.com/example/av1/releases/download/1.0.0/com.example.av1-1.0.0.flowmodule",
        "sha256": String(repeating: "ab", count: 32), "repository": "https://github.com/example/av1", "license": "MIT",
    ]

    private func catalog(_ entries: [Any], extra: [String: Any] = [:]) throws -> ModuleCatalog {
        try ModuleCatalog(json: JSONSerialization.data(withJSONObject: extra.merging(["modules": entries]) { $1 }))
    }

    private func entry(_ fields: [String: any Sendable] = [:], removing: String? = nil) -> [String: any Sendable] {
        valid.merging(fields) { $1 }.filter { $0.key != removing }
    }

    @Test func readsEntries() throws {
        let list = try catalog([entry(["future": true])], extra: ["generated": "2026-01-01"])
        #expect(list.problems.isEmpty)
        let module = try #require(list.modules.first)
        #expect(module.id == "com.example.av1")
        #expect(module.version.description == "1.0.0")
        #expect(module.sha256 == String(repeating: "ab", count: 32))
        #expect(module.repository == URL(string: "https://github.com/example/av1"))
    }

    /// An entry that does not check out is left out with why; the others stay.
    @Test(arguments: [
        (["id": "av1"], "invalid module id av1: use reverse DNS, e.g. com.example.hello (letters, digits, and -, with dots)"),
        (["id": "dev.lanstar.flow.av1"], "module id dev.lanstar.flow.av1 uses the reserved prefix dev.lanstar.flow."),
        (["name": ""], "the entry has an invalid name: use a non-empty string"),
        (["version": "1.0"], "the entry has an invalid version: use SemVer, e.g. 1.2.0"),
        (["abi": true], "the entry has an invalid abi: use an ABI major, e.g. 0"),
        (["abi": -1], "the entry has an invalid abi: use an ABI major, e.g. 0"),
        (["sha256": String(repeating: "AB", count: 32)], "the entry has an invalid sha256: use 64 lowercase hex digits"),
        (["sha256": "ab"], "the entry has an invalid sha256: use 64 lowercase hex digits"),
        (["url": "http://example.com/a.flowmodule"], "the entry has an invalid url: use an https URL"),
        (["repository": "github.com/example/av1"], "the entry has an invalid repository: use an https URL"),
        (["license": 1], "the entry has an invalid license: use an SPDX license expression, e.g. MIT"),
    ] as [([String: any Sendable], String)])
    func leavesOutAnInvalidEntry(fields: [String: any Sendable], problem: String) throws {
        let list = try catalog([entry(fields), entry(["id": "com.example.other"])])
        #expect(list.modules.map(\.id) == ["com.example.other"])
        #expect(list.problems == ["modules[0]: \(problem)"])
    }

    @Test func rejectsARepeatedIDOrAMissingKey() throws {
        let list = try catalog([entry(), entry(["id": "Com.Example.AV1"]), entry(removing: "description"), "x"])
        #expect(list.modules.count == 1)
        #expect(list.problems == ["modules[1]: Com.Example.AV1 is listed twice", "modules[2]: the entry lacks description", "modules[3]: not a JSON object"])
    }

    @Test func rejectsAnotherShape() {
        #expect(throws: ModuleFormatError.invalidCatalog(#"not a JSON object with a "modules" list"#)) {
            try ModuleCatalog(json: Data("[]".utf8))
        }
        #expect(throws: ModuleFormatError.self) { try ModuleCatalog(json: Data("{".utf8)) }
    }
}
