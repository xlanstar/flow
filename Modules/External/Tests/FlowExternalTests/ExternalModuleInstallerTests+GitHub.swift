@testable import FlowExternal
import CryptoKit
import FlowModuleAPI
import FlowModuleFormat
import Foundation
import Testing

/// Installing and updating from GitHub releases, served by `GitHubStub`.
extension ExternalModuleInstallerTests {
    typealias Failure = ExternalModuleInstaller.Failure

    /// `<owner>/synthetic`, with an owner of its own so tests running together route apart.
    func repository() -> String {
        "test-\(UUID().uuidString.lowercased())/synthetic"
    }

    func api(_ repository: String, _ path: String) throws -> URL {
        try #require(URL(string: "https://api.github.com/repos/\(repository)/releases/\(path)"))
    }

    func github(_ repository: String, _ path: String = "") throws -> URL {
        try #require(URL(string: "https://github.com/\(repository)\(path)"))
    }

    /// Routes the API's answer at each of `paths` (`latest`, `tags/<tag>`) to a release with `assets`, which download
    /// `module` if given.
    func publish(
        _ module: URL?, in repository: String, tag: String, at paths: [String] = ["latest"], assets: [String] = ["synthetic.flowmodule"]
    ) throws {
        let body = try GitHubStub.release(of: repository, tag: tag, assets: assets)
        for path in paths {
            try GitHubStub.route(api(repository, path), .init(body: body))
        }
        guard let module else { return }
        for asset in assets {
            try GitHubStub.route(github(repository, "/releases/download/\(tag)/\(asset)"), .init(body: Data(contentsOf: module)))
        }
    }

    /// The latest release, a release's tag page, and an asset URL each download the release's one `.flowmodule`
    /// asset; the receipt records the repository.
    @Test func installsFromGitHub() async throws {
        let repository = repository()
        let file = try await moduleFile()
        try publish(file, in: repository, tag: "v1.0.0", at: ["latest", "tags/v1.0.0"], assets: ["notes.txt", "synthetic.flowmodule"])
        for path in ["", "/releases/tag/v1.0.0", "/releases/download/v1.0.0/synthetic.flowmodule"] {
            let prepared = try await installer.prepare(github(repository, path))
            #expect([prepared.id, prepared.version, prepared.source] == [id, "1.0.0", "github:\(repository)"], "\(path)")
            #expect(prepared.change == .install)
            #expect(!prepared.replacesOtherSource)
            installer.cancel(prepared.preparation)
        }
        #expect(try !GitHubStub.requested(github(repository, "/releases/download/v1.0.0/notes.txt")))

        try await installer.install(installer.prepare(github(repository)).preparation)
        let receipt = try receipt()
        #expect(receipt.source == "github:\(repository)")
        #expect(try receipt.sha256 == SHA256.hash(data: Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined())
        #expect(record.installed.map(\.source) == ["github:\(repository)"])
        #expect(staged.isEmpty)
    }

    @Test func reportsWhatGitHubDidNotGive() async throws {
        let repository = repository()
        try publish(nil, in: repository, tag: "none", at: ["tags/none"], assets: ["notes.txt"])
        try publish(nil, in: repository, tag: "two", at: ["tags/two"], assets: ["a.flowmodule", "b.FlowModule"])
        try publish(nil, in: repository, tag: "gone", at: ["tags/gone"])
        try GitHubStub.route(github(repository, "/releases/download/gone/synthetic.flowmodule"), .init(status: 410))
        try GitHubStub.route(api(repository, "latest"), .init(status: 404))
        let cases: [(path: String, failure: Failure)] = [
            ("/releases/tag/none", .noModuleAsset),
            ("/releases/tag/two", .multipleModuleAssets(["a.flowmodule", "b.FlowModule"])),
            ("", .httpStatus(404)),
            ("/releases/tag/gone", .httpStatus(410)),
        ]
        for (path, failure) in cases {
            await #expect(throws: failure, "\(path)") { try await installer.prepare(github(repository, path)) }
        }
        try GitHubStub.route(api(repository, "tags/odd"), .init(body: Data("{}".utf8)))
        try GitHubStub.route(api(repository, "tags/offline"), .init(failure: .notConnectedToInternet))
        for path in ["/releases/tag/odd", "/releases/tag/offline"] {
            let error = await #expect(throws: Failure.self, "\(path)") { try await installer.prepare(github(repository, path)) }
            if case .network = error {} else { Issue.record("\(path): \(String(describing: error))") }
        }
        for url in ["https://example.com/synthetic.flowmodule", "https://github.com/\(repository)/issues"] {
            await #expect(throws: Failure.unsupportedURL) { try await installer.prepare(#require(URL(string: url))) }
        }
        #expect(staged.isEmpty)
        #expect(!exists(id))
    }

    @Test func cancellingStopsTheDownload() async throws {
        let repository = repository()
        let download = try github(repository, "/releases/download/v1.0.0/synthetic.flowmodule")
        try publish(nil, in: repository, tag: "v1.0.0")
        GitHubStub.route(download, .init(hangs: true))
        let installer = installer
        let url = try github(repository)
        let task = Task { try await installer.prepare(url) }
        // Bounded: a prepare that fails before downloading would never send the request.
        for _ in 0..<500 where !GitHubStub.requested(download) {
            try await Task.sleep(for: .milliseconds(10))
        }
        task.cancel()
        guard GitHubStub.requested(download) else {
            await Issue.record("No download request: \(String(describing: task.result))")
            return
        }
        await #expect(throws: Failure.cancelled) { try await task.value }
        #expect(staged.isEmpty)
    }

    /// Only modules installed from GitHub are checked; a repository without a release or a module asset, or whose tag
    /// is not a version, offers none.
    @Test func checksGitHubForUpdates() async throws {
        let owner = "test-\(UUID().uuidString.lowercased())"
        func install(_ name: String, active: String?, source: String) throws {
            let folder = directory.appending(path: "com.example.\(name)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try ModuleReceipt(active: active.flatMap(SemanticVersion.init), source: source).write(to: folder.appending(path: "receipt.json"))
        }
        // Each unrouted, so a request for it fails the check.
        try install("file", active: "1.0.0", source: "file")
        try install("uninstalled", active: nil, source: "github:\(owner)/uninstalled")
        for (name, tag) in [("newer", "v1.1.0"), ("current", "1.0.0"), ("nightly", "nightly")] {
            try install(name, active: "1.0.0", source: "github:\(owner)/\(name)")
            try publish(nil, in: "\(owner)/\(name)", tag: tag)
        }
        try install("bare", active: "1.0.0", source: "github:\(owner)/bare")
        try publish(nil, in: "\(owner)/bare", tag: "v2.0.0", assets: [])
        try install("gone", active: "1.0.0", source: "github:\(owner)/gone")
        try GitHubStub.route(api("\(owner)/gone", "latest"), .init(status: 404))

        let updates = try await installer.checkForUpdates()
        let url = try github("\(owner)/newer", "/releases/download/v1.1.0/synthetic.flowmodule")
        #expect(updates == [.init(id: "com.example.newer", version: "1.0.0", newVersion: "1.1.0", url: url)])

        try GitHubStub.route(api("\(owner)/gone", "latest"), .init(status: 403))
        await #expect(throws: Failure.httpStatus(403)) { try await installer.checkForUpdates() }
    }

    /// An update installs as any module does, through `prepare`; replacing a module from another source is flagged.
    @Test func updatesThroughPrepare() async throws {
        let repository = repository()
        try await publish(moduleFile(version: "1.0.0"), in: repository, tag: "v1.0.0")
        try await installer.install(installer.prepare(github(repository)).preparation)
        try await publish(moduleFile(version: "1.1.0"), in: repository, tag: "v1.1.0")
        let update = try #require(try await installer.checkForUpdates().first)
        let prepared = try await installer.prepare(update.url)
        #expect(prepared.change == .upgrade(from: "1.0.0"))
        #expect(!prepared.replacesOtherSource)
        installer.cancel(prepared.preparation)

        try await installer.install(installer.prepare(moduleFile(version: "1.0.0")).preparation)
        let other = try await installer.prepare(github(repository))
        #expect(other.change == .upgrade(from: "1.0.0"))
        #expect(other.replacesOtherSource)
        #expect(try await !installer.prepare(moduleFile(version: "1.0.0")).replacesOtherSource)
    }
}
