@testable import FlowModuleCLI
import FlowModuleFormat
import Foundation
import Testing

struct CatalogLintTests {
    /// A module packed with `manifest`'s fields, and a list naming it as `entry` overrides, downloaded from the packed
    /// file whatever its URL.
    private struct Fixture {
        let directory: TemporaryDirectory
        let archive: URL
        let sha256: String

        init(
            manifest: [String: any Sendable] = ["license": "MIT", "repository": "https://github.com/example/packed"],
            carriesLicense: Bool = true
        ) throws {
            directory = try TemporaryDirectory()
            let manifest = try directory.writeManifest(manifest)
            let licenses = try carriesLicense ? [directory.write("MIT", to: "LICENSE")] : []
            let packer = try ModulePacker(
                binary: directory.compile(moduleSource(), to: "Packed.dylib"), manifest: manifest, contents: BundleContents(licenses: licenses)
            )
            archive = try packer.pack(to: nil, defaultDirectory: directory.url).archive
            sha256 = try Checksum.sha256(of: archive)
        }

        func lint(_ entries: [[String: any Sendable]], offline: Bool = false) throws -> [String] {
            let list = directory.url("modules.json")
            try JSONSerialization.data(withJSONObject: ["modules": entries]).write(to: list)
            var lines: [String] = []
            try CatalogLint(file: list, offline: offline).run(
                download: { _, destination throws(ToolError) in try Tool.run("/usr/bin/ditto", [archive.path, destination.path]) },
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
        let fixture = try Fixture(manifest: ["license": "MIT"])
        let entries = [
            fixture.entry(["sha256": String(repeating: "0", count: 64)]),
            fixture.entry(["id": "com.example.other", "name": "Other", "version": "1.2.4", "abi": 1, "license": "Apache-2.0"]),
        ]
        #expect(throws: ToolError("""
        com.example.packed 1.2.3: the download's SHA-256 is \(fixture.sha256)
        com.example.other 1.2.4: the module's flowmodule.json has id com.example.packed, name Packed, version 1.2.3, abi 0, \
        license MIT, repository none
        """)) {
            try fixture.lint(entries)
        }
    }

    @Test func rejectsAModuleWithoutItsLicense() throws {
        let fixture = try Fixture(carriesLicense: false)
        #expect(throws: ToolError("""
        com.example.packed 1.2.3: no LICENSE in Contents/Resources, whose notice most licenses require in every copy; \
        flow-module build copies the project's LICENSE, LICENSE.txt, or LICENSE.md
        """)) {
            try fixture.lint([fixture.entry()])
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
        modules.json: modules[2]: the entry has an invalid url: use an https URL
        com.example.other 1.2.3: the module's flowmodule.json has id com.example.packed
        """)) {
            try fixture.lint(entries)
        }
        #expect(throws: ToolError("""
        modules.json: modules[1]: COM.example.packed is listed twice
        modules.json: modules[2]: the entry has an invalid url: use an https URL
        """)) {
            try fixture.lint(entries, offline: true)
        }
    }
}
