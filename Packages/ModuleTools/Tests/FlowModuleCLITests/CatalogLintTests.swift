@testable import FlowModuleCLI
import FlowModuleFormat
import Foundation
import Testing

struct CatalogLintTests {
    /// A packed module, and a list naming it as `entry` overrides, downloaded from the packed file whatever its URL.
    private struct Fixture {
        let directory: TemporaryDirectory
        let archive: URL
        let sha256: String

        init() throws {
            directory = try TemporaryDirectory()
            let manifest = try directory.writeManifest(["license": "MIT", "repository": "https://github.com/example/packed"])
            let packer = try ModulePacker(binary: directory.compile(moduleSource(), to: "Packed.dylib"), manifest: manifest)
            archive = try packer.pack(to: nil, defaultDirectory: directory.url).archive
            sha256 = try Checksum.sha256(of: archive)
        }

        func lint(_ entries: [[String: any Sendable]], offline: Bool = false) throws(ToolError) -> [String] {
            let list = directory.url("modules.json")
            // swiftlint:disable:next force_try - the fixture's JSON
            try! JSONSerialization.data(withJSONObject: ["modules": entries]).write(to: list)
            var lines: [String] = []
            try CatalogLint(file: list, offline: offline).run(
                download: { _, destination throws(ToolError) in
                    do {
                        try FileManager.default.copyItem(at: archive, to: destination)
                    } catch {
                        throw ToolError(error.localizedDescription)
                    }
                },
                report: { lines.append($0) }
            )
            return lines
        }

        func entry(_ fields: [String: any Sendable] = [:]) -> [String: any Sendable] {
            let valid: [String: any Sendable] = [
                "id": "com.example.packed", "name": "Packed", "description": "Packs.", "version": "1.2.3", "abi": 0,
                "url": "https://example.com/com.example.packed-1.2.3.flowmodule", "sha256": sha256,
                "repository": "https://github.com/example/packed", "license": "MIT",
            ]
            return valid.merging(fields) { $1 }
        }
    }

    @Test func passesAModuleAsListed() throws {
        let fixture = try Fixture()
        #expect(try fixture.lint([fixture.entry()]) == ["com.example.packed 1.2.3: ok"])
        #expect(try fixture.lint([fixture.entry()], offline: true) == ["com.example.packed 1.2.3: listed"])
        #expect(try fixture.lint([]).isEmpty)
    }

    @Test func rejectsADownloadUnlikeTheEntry() throws {
        let fixture = try Fixture()
        let zeros = String(repeating: "0", count: 64)
        #expect(throws: ToolError("com.example.packed 1.2.3: the download's SHA-256 is \(fixture.sha256)")) {
            try fixture.lint([fixture.entry(["sha256": zeros])])
        }
        #expect(throws: ToolError("""
        com.example.packed 1.2.4: the module's flowmodule.json has version 1.2.3; the module's flowmodule.json has license MIT
        """)) {
            try fixture.lint([fixture.entry(["version": "1.2.4", "license": "Apache-2.0"])])
        }
    }

    /// Every problem, of the list and of each module; offline checks the list only.
    @Test func reportsEveryProblem() throws {
        let fixture = try Fixture()
        let entries = [
            fixture.entry(), fixture.entry(["id": "COM.example.packed"]), fixture.entry(["url": "http://example.com/a.flowmodule"]),
            fixture.entry(["id": "com.example.other"]),
        ]
        #expect(throws: ToolError("""
        modules.json: modules[1]: COM.example.packed is listed twice
        modules.json: modules[2]: url is not an https URL
        com.example.other 1.2.3: the module's flowmodule.json has id com.example.packed
        """)) {
            try fixture.lint(entries)
        }
        #expect(throws: ToolError("modules.json: modules[1]: COM.example.packed is listed twice\nmodules.json: modules[2]: url is not an https URL")) {
            try fixture.lint(entries, offline: true)
        }
    }

    @Test func comparesTheManifest() throws {
        let listed: [String: any Sendable] = [
            "id": "com.example.av1", "name": "AV1", "description": "Decodes AV1.", "version": "1.0.0", "abi": 0,
            "url": "https://example.com/a.flowmodule", "sha256": String(repeating: "ab", count: 32),
            "repository": "https://github.com/example/av1", "license": "MIT",
        ]
        let entry = try #require(try ModuleCatalog(json: JSONSerialization.data(withJSONObject: ["modules": [listed]])).modules.first)
        var manifest = try ModuleManifest(json: JSONSerialization.data(withJSONObject: [
            "id": "com.example.av1", "name": "AV1", "version": "1.0.0", "abi": 0, "license": "MIT",
            "repository": "https://github.com/example/av1",
        ]))
        #expect(CatalogLint.mismatches(of: entry, manifest).isEmpty)
        manifest.name = "Other"
        manifest.repository = nil
        #expect(CatalogLint.mismatches(of: entry, manifest) == [
            "the module's flowmodule.json has name Other", "the module's flowmodule.json has repository none",
        ])
    }
}
