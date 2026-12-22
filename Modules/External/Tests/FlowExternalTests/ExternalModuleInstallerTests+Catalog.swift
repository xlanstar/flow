@testable import FlowExternal
import FlowModuleAPI
import FlowModuleFormat
import FlowPlayerAPI
import Foundation
import Testing

/// Installing and updating from Community Modules (docs/architecture/modules.md#community-modules), served by
/// `GitHubStub` at `catalogURL`.
extension ExternalModuleInstallerTests {
    /// A list entry for `file`, routed at a URL of its own, with `fields` over its keys.
    func entry(for file: URL, version: String, _ fields: [String: any Sendable] = [:]) throws -> [String: any Sendable] {
        let url = try #require(URL(string: "https://flow.test/\(UUID().uuidString)/\(id)-\(version).flowmodule"))
        try GitHubStub.route(url, .init(body: Data(contentsOf: file)))
        let entry: [String: any Sendable] = try [
            "id": id, "name": "Synthetic", "description": "A test module.", "version": version, "abi": 0,
            "url": url.absoluteString, "sha256": sha256(of: file), "repository": "https://github.com/example/synthetic",
            "license": "MIT",
        ]
        return entry.merging(fields) { $1 }
    }

    /// Routes Community Modules to `entries`.
    func list(_ entries: [Any], headers: [String: String] = [:]) throws {
        let body = try JSONSerialization.data(withJSONObject: ["modules": entries])
        GitHubStub.route(catalogURL, .init(body: body, headers: headers))
    }

    /// Only entries whose ABI this Flow loads are offered; an entry that does not read is left out. A module listed
    /// installs as `catalog`.
    @Test func installsFromCommunityModules() async throws {
        let file = try await moduleFile(version: "1.1.0")
        try list([
            entry(for: file, version: "1.1.0"),
            entry(for: file, version: "1.1.0", ["id": "com.example.future", "abi": 99]),
            ["id": "com.example.broken"],
        ])
        let entries = try await installer.catalogModules()
        #expect(entries.map(\.id) == [id])
        let listed = try #require(entries.first)
        #expect([listed.name, listed.summary, listed.version, listed.license] == ["Synthetic", "A test module.", "1.1.0", "MIT"])

        let prepared = try await installer.prepare(listed) { _, _ in }
        #expect([prepared.id, prepared.version, prepared.source] == [id, "1.1.0", "catalog"])
        try installer.install(prepared.preparation)
        #expect(try receipt().source == "catalog")
        #expect(try receipt().sha256 == sha256(of: file))
        #expect(record.installed.map(\.source) == ["catalog"])
    }

    /// A download other than the file listed is not extracted; one whose manifest is another module or version is
    /// refused.
    @Test func refusesAFileOtherThanListed() async throws {
        let file = try await moduleFile(version: "1.1.0")
        try list([
            entry(for: file, version: "1.1.0", ["sha256": String(repeating: "0", count: 64)]),
            entry(for: file, version: "1.2.0", ["id": "com.example.other"]),
        ])
        let entries = try await installer.catalogModules()
        try #require(entries.count == 2)
        await #expect(throws: Failure.checksumMismatch) { try await installer.prepare(entries[0]) { _, _ in } }
        await #expect(throws: Failure.invalidModule("Community Modules lists com.example.other 1.2.0, not \(id) 1.1.0")) {
            try await installer.prepare(entries[1]) { _, _ in }
        }
        #expect(staged.isEmpty)
        #expect(!exists(id))
    }

    /// The list is revalidated by its ETag, and its cached copy stands in when the server cannot be reached; without
    /// a copy, the failure is reported.
    @Test func revalidatesAndCachesTheList() async throws {
        let file = try await moduleFile(version: "1.0.0")
        try list([entry(for: file, version: "1.0.0")], headers: ["ETag": #""v1""#])
        #expect(try await installer.catalogModules().map(\.version) == ["1.0.0"])
        #expect(GitHubStub.header("If-None-Match", of: catalogURL) == nil)

        GitHubStub.route(catalogURL, .init(status: 304))
        #expect(try await installer.catalogModules().map(\.version) == ["1.0.0"])
        #expect(GitHubStub.header("If-None-Match", of: catalogURL) == #""v1""#)

        GitHubStub.route(catalogURL, .init(failure: .notConnectedToInternet))
        #expect(try await installer.catalogModules().map(\.version) == ["1.0.0"])
        GitHubStub.route(catalogURL, .init(status: 500))
        #expect(try await installer.catalogModules().map(\.version) == ["1.0.0"])

        try FileManager.default.removeItem(at: catalogCache)
        await #expect(throws: Failure.httpStatus(500)) { try await installer.catalogModules() }
        GitHubStub.route(catalogURL, .init(body: Data("[]".utf8)))
        let error = await #expect(throws: Failure.self) { try await installer.catalogModules() }
        if case .network = error {} else { Issue.record("Not a network failure: \(String(describing: error))") }
    }

    /// A cached copy that does not read is not revalidated: a 304 would keep it.
    @Test func fetchesTheListAgainOverACorruptCopy() async throws {
        try await list([entry(for: moduleFile(), version: "1.0.0")], headers: ["ETag": #""v1""#])
        _ = try await installer.catalogModules()
        // The ETag's line stays.
        let tag = try Data(contentsOf: catalogCache).prefix { $0 != UInt8(ascii: "\n") }
        try (tag + Data("\n{".utf8)).write(to: catalogCache)

        #expect(try await installer.catalogModules().map(\.id) == [id])
        #expect(GitHubStub.header("If-None-Match", of: catalogURL) == nil)
        _ = try await installer.catalogModules()
        #expect(GitHubStub.header("If-None-Match", of: catalogURL) == #""v1""#)
    }

    /// Cancelled, not answered from the cached copy as when the server fails.
    @Test func cancellingStopsLoadingTheList() async throws {
        try await list([entry(for: moduleFile(), version: "1.0.0")])
        _ = try await installer.catalogModules()
        GitHubStub.route(catalogURL, .init(hangs: true))
        let installer = installer
        let task = Task { try await installer.catalogModules() }
        // Bounded: a load that fails before asking would never send the request.
        for _ in 0..<500 where GitHubStub.requests(of: catalogURL).count < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(GitHubStub.requests(of: catalogURL).count == 2)
        task.cancel()
        await #expect(throws: Failure.cancelled) { try await task.value }
    }

    /// Modules installed from Community Modules update to the newer version it lists, the list asked once; modules
    /// from elsewhere do not, even if listed.
    @Test func checksCommunityModulesForUpdates() async throws {
        try writeReceipt(of: id, active: "1.0.0", source: "catalog")
        try writeReceipt(of: "com.example.current", active: "2.0.0", source: "catalog")
        try writeReceipt(of: "com.example.file", active: "1.0.0", source: "file")
        let file = try await moduleFile(version: "1.1.0")
        let newer = try entry(for: file, version: "1.1.0")
        try list([
            newer,
            entry(for: file, version: "2.0.0", ["id": "com.example.current"]),
            entry(for: file, version: "9.0.0", ["id": "com.example.file"]),
        ])

        let updates = try await installer.checkForUpdates()
        #expect(updates.map(\.id) == [id])
        let update = try #require(updates.first)
        #expect([update.version, update.newVersion] == ["1.0.0", "1.1.0"])
        guard case .catalog(let listed) = update.source else {
            Issue.record("Not from Community Modules: \(update)")
            return
        }
        #expect(listed.url.absoluteString == newer["url"] as? String)
        #expect(GitHubStub.requests(of: catalogURL).count == 1)
        let prepared = try await installer.prepare(listed) { _, _ in }
        #expect(prepared.change == .upgrade(from: "1.0.0"))
        #expect(!prepared.replacesOtherSource)
    }
}
