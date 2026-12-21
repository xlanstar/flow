@testable import FlowExternal
import CryptoKit
import FlowModuleAPI
import FlowModuleFormat
import Foundation
import Testing

/// Installing and updating from GitHub releases, served by `GitHubStub`.
extension ExternalModuleInstallerTests {
    typealias Failure = ExternalModuleInstaller.Failure
    typealias Release = [String: any Sendable]

    /// `<owner>/synthetic`, with an owner of its own so tests running together route apart.
    func repository() -> String {
        "test-\(UUID().uuidString.lowercased())/synthetic"
    }

    /// `path` under `repository` in the GitHub REST API.
    func api(_ repository: String, _ path: String) throws -> URL {
        try #require(URL(string: "https://api.github.com/repos/\(repository)/\(path)"))
    }

    func github(_ repository: String, _ path: String = "") throws -> URL {
        try #require(URL(string: "https://github.com/\(repository)\(path)"))
    }

    /// The asset `name` of the release `tag`.
    func download(_ repository: String, tag: String, _ name: String) throws -> URL {
        try github(repository, "/releases/download/\(tag)/\(name)")
    }

    func release(_ repository: String, tag: String, assets: [String], draft: Bool = false, prerelease: Bool = false) -> Release {
        GitHubStub.release(of: repository, tag: tag, assets: assets, draft: draft, prerelease: prerelease)
    }

    /// Routes the API's list of `repository`'s releases, and the tag of each of `releases`.
    func publish(_ releases: [Release], in repository: String) throws {
        try GitHubStub.route(api(repository, "releases?per_page=100"), .init(body: JSONSerialization.data(withJSONObject: releases)))
        for release in releases {
            let tag = try #require(release["tag_name"] as? String)
            try GitHubStub.route(api(repository, "releases/tags/\(tag)"), .init(body: JSONSerialization.data(withJSONObject: release)))
        }
    }

    /// Routes the download of `asset` of the release `tag` to `module`.
    func serve(_ module: URL, in repository: String, tag: String, asset: String) throws {
        try GitHubStub.route(download(repository, tag: tag, asset), .init(body: Data(contentsOf: module)))
    }

    /// Routes `<path>/flowmodule.json` on `main` to a manifest with `id`.
    func publishManifest(id: String, at path: String, in repository: String) throws {
        let manifest = try JSONSerialization.data(withJSONObject: TestModule.manifest.merging(["id": id]) { $1 })
        try GitHubStub.route(api(repository, "contents/\(path)/flowmodule.json?ref=main"), .init(body: manifest))
    }

    /// The repository, a release's tag page, a module's folder, and an asset URL each download the newest
    /// `<id>-<version>.flowmodule` they name, skipping drafts and prereleases; the receipt records the repository.
    @Test func installsFromGitHub() async throws {
        let repository = repository()
        let file = try await moduleFile(version: "1.1.0")
        try publish([
            release(repository, tag: "v2.0.0", assets: ["\(id)-2.0.0.flowmodule"], draft: true),
            release(repository, tag: "v1.2.0-beta.1", assets: ["\(id)-1.2.0-beta.1.flowmodule"], prerelease: true),
            release(repository, tag: "v1.1.0", assets: ["notes.txt", "\(id)-1.1.0.flowmodule"]),
            release(repository, tag: "v1.0.0", assets: ["\(id)-1.0.0.flowmodule"]),
        ], in: repository)
        try serve(file, in: repository, tag: "v1.1.0", asset: "\(id)-1.1.0.flowmodule")
        try publishManifest(id: id, at: "Modules/Synthetic", in: repository)
        for path in ["", "/releases/tag/v1.1.0", "/tree/main/Modules/Synthetic", "/releases/download/v1.1.0/\(id)-1.1.0.flowmodule"] {
            let prepared = try await installer.prepare(github(repository, path))
            #expect([prepared.id, prepared.version, prepared.source] == [id, "1.1.0", "github:\(repository)"], "\(path)")
            #expect(prepared.change == .install)
            #expect(!prepared.replacesOtherSource)
            installer.cancel(prepared.preparation)
        }
        #expect(try !GitHubStub.requested(download(repository, tag: "v1.1.0", "notes.txt")))

        try await installer.install(installer.prepare(github(repository)).preparation)
        let receipt = try receipt()
        #expect(receipt.source == "github:\(repository)")
        #expect(try receipt.sha256 == SHA256.hash(data: Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined())
        #expect(record.installed.map(\.source) == ["github:\(repository)"])
        #expect(staged.isEmpty)
    }

    /// A repository or release with more than one module installs one by its folder or asset URL.
    @Test func installsFromARepositoryOfModules() async throws {
        let repository = repository()
        let other = "com.example.other"
        try publish([
            release(repository, tag: "other-v2.0.0", assets: ["\(other)-2.0.0.flowmodule"]),
            release(repository, tag: "synthetic-v1.1.0", assets: ["\(id)-1.1.0.flowmodule"]),
            release(repository, tag: "both", assets: ["\(other)-1.0.0.flowmodule", "\(id)-1.0.0.flowmodule"]),
        ], in: repository)
        try await serve(moduleFile(version: "1.1.0"), in: repository, tag: "synthetic-v1.1.0", asset: "\(id)-1.1.0.flowmodule")
        // The id installed is the manifest's: the version tells which asset was downloaded.
        try await serve(moduleFile(version: "2.0.0"), in: repository, tag: "other-v2.0.0", asset: "\(other)-2.0.0.flowmodule")
        try publishManifest(id: id, at: "Modules/Synthetic", in: repository)
        try publishManifest(id: other, at: "Modules/Other", in: repository)

        for path in ["", "/releases/tag/both"] {
            await #expect(throws: Failure.multipleModules([other, id]), "\(path)") { try await installer.prepare(github(repository, path)) }
        }
        let cases = [
            ("/tree/main/Modules/Synthetic", "1.1.0"),
            ("/tree/main/Modules/Other", "2.0.0"),
            ("/releases/tag/synthetic-v1.1.0", "1.1.0"),
            ("/releases/download/other-v2.0.0/\(other)-2.0.0.flowmodule", "2.0.0"),
        ]
        for (path, version) in cases {
            let prepared = try await installer.prepare(github(repository, path))
            #expect([prepared.version, prepared.source] == [version, "github:\(repository)"], "\(path)")
            installer.cancel(prepared.preparation)
        }
        // GitHub answers a contents request with JSON and the file in base64 unless asked for the file as is.
        #expect(try GitHubStub.accept(of: api(repository, "contents/Modules/Other/flowmodule.json?ref=main")) == "application/vnd.github.raw+json")
        #expect(try GitHubStub.accept(of: api(repository, "releases?per_page=100")) == "application/vnd.github+json")
        #expect(staged.isEmpty)
    }

    /// A name not `<id>-<version>.flowmodule` installs only as its release's one `.flowmodule`, by tag or asset URL.
    @Test func installsAnAssetNamedOtherwise() async throws {
        let repository = repository()
        try publish([
            release(repository, tag: "two", assets: ["a.flowmodule", "b.FlowModule"]),
            release(repository, tag: "nightly", assets: ["notes.txt", "synthetic.flowmodule"]),
        ], in: repository)
        try await serve(moduleFile(version: "1.0.0"), in: repository, tag: "nightly", asset: "synthetic.flowmodule")
        for path in ["/releases/tag/nightly", "/releases/download/nightly/synthetic.flowmodule"] {
            let prepared = try await installer.prepare(github(repository, path))
            #expect([prepared.id, prepared.version] == [id, "1.0.0"], "\(path)")
            installer.cancel(prepared.preparation)
        }
        for path in ["", "/releases/tag/two"] {
            await #expect(throws: Failure.noModuleAsset, "\(path)") { try await installer.prepare(github(repository, path)) }
        }
        try await installer.install(installer.prepare(github(repository, "/releases/tag/nightly")).preparation)
        #expect(try await installer.checkForUpdates().isEmpty)
    }

    @Test func reportsWhatGitHubDidNotGive() async throws {
        let repository = repository()
        try publish([
            release(repository, tag: "none", assets: ["notes.txt"]),
            release(repository, tag: "gone", assets: ["\(id)-1.0.0.flowmodule"]),
        ], in: repository)
        try GitHubStub.route(download(repository, tag: "gone", "\(id)-1.0.0.flowmodule"), .init(status: 410))
        try publishManifest(id: "com.example.unreleased", at: "Unreleased", in: repository)
        try GitHubStub.route(api(repository, "contents/Invalid/flowmodule.json?ref=main"), .init(body: Data("{}".utf8)))
        let missing = self.repository()
        try GitHubStub.route(api(missing, "releases?per_page=100"), .init(status: 404))
        let cases: [(url: URL, failure: Failure)] = try [
            (github(repository, "/releases/tag/none"), .noModuleAsset),
            (github(repository, "/tree/main/Unreleased"), .noModuleAsset),
            (github(repository, "/tree/main/Invalid"), .invalidModule(ModuleFormatError.missingField("id").description)),
            (github(repository, "/tree/main/Absent"), .httpStatus(599)),
            (github(missing), .httpStatus(404)),
            (github(repository, "/releases/tag/gone"), .httpStatus(410)),
        ]
        for (url, failure) in cases {
            await #expect(throws: failure, "\(url)") { try await installer.prepare(url) }
        }
        try GitHubStub.route(api(repository, "releases/tags/odd"), .init(body: Data("{}".utf8)))
        try GitHubStub.route(api(repository, "releases/tags/offline"), .init(failure: .notConnectedToInternet))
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

    /// Cancelling stops the download, here once it reported progress.
    @Test func cancellingStopsTheDownload() async throws {
        let repository = repository()
        let download = try download(repository, tag: "v1.0.0", "\(id)-1.0.0.flowmodule")
        try publish([release(repository, tag: "v1.0.0", assets: ["\(id)-1.0.0.flowmodule"])], in: repository)
        GitHubStub.route(download, .init(body: Data(count: 1000), declaresLength: true, hangs: true))
        let installer = installer
        let url = try github(repository)
        let progress = DownloadRecord()
        let task = Task { try await installer.prepare(url, progress: progress.add) }
        // Bounded: a prepare that fails before downloading would never send the request.
        for _ in 0..<500 where progress.received.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        task.cancel()
        guard !progress.received.isEmpty else {
            await Issue.record("No download progress: \(String(describing: task.result))")
            return
        }
        #expect(progress.received == [1000])
        #expect(progress.totals == [1000])
        await #expect(throws: Failure.cancelled) { try await task.value }
        #expect(staged.isEmpty)
    }

    /// A download reports its bytes and total, if the response gives one, at most every
    /// `DownloadProgressReporter.interval`, not every piece, and all of a known total last; a file reports none.
    @Test(arguments: [true, false]) func reportsTheDownloadProgress(declaresLength: Bool) async throws {
        let repository = repository()
        let asset = "\(id)-1.0.0.flowmodule"
        try publish([release(repository, tag: "v1.0.0", assets: [asset])], in: repository)
        let file = try await moduleFile(version: "1.0.0")
        let body = try Data(contentsOf: file)
        let pieces = 20
        try GitHubStub.route(download(repository, tag: "v1.0.0", asset), .init(body: body, declaresLength: declaresLength, pieces: pieces))
        let progress = DownloadRecord()
        let prepared = try await installer.prepare(github(repository), progress: progress.add)
        #expect(prepared.version == "1.0.0")
        // Each piece arrives `pieceInterval` after the one before, so the download lasts several intervals.
        #expect((2..<pieces).contains(progress.received.count), "\(progress.received)")
        #expect(progress.received == progress.received.sorted())
        #expect(progress.received.allSatisfy { $0 > 0 && $0 <= body.count })
        #expect(progress.totals.allSatisfy { $0 == (declaresLength ? Int64(body.count) : nil) })
        if declaresLength {
            #expect(progress.received.last == Int64(body.count), "The last report, once complete")
        }

        _ = try await installer.prepare(file) { _, _ in Issue.record("A file has no download") }
    }

    /// Only modules installed from GitHub are checked, each repository once; a repository not found, or without a
    /// `<id>-<version>.flowmodule` for a module, offers none for it.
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
        for (name, asset) in [("newer", "com.example.newer-1.1.0"), ("current", "com.example.current-1.0.0"), ("nightly", "nightly")] {
            try install(name, active: "1.0.0", source: "github:\(owner)/\(name)")
            try publish([release("\(owner)/\(name)", tag: "v", assets: ["\(asset).flowmodule"])], in: "\(owner)/\(name)")
        }
        try install("bare", active: "1.0.0", source: "github:\(owner)/bare")
        try publish([release("\(owner)/bare", tag: "v2.0.0", assets: [])], in: "\(owner)/bare")
        try install("gone", active: "1.0.0", source: "github:\(owner)/gone")
        try GitHubStub.route(api("\(owner)/gone", "releases?per_page=100"), .init(status: 404))
        let shared = "\(owner)/shared"
        try install("a", active: "1.0.0", source: "github:\(shared)")
        try install("b", active: "1.0.0", source: "github:\(shared)")
        try publish([
            release(shared, tag: "b-v1.0.1", assets: ["com.example.b-1.0.1.flowmodule"]),
            release(shared, tag: "a-v1.2.0", assets: ["com.example.a-1.2.0.flowmodule"]),
            release(shared, tag: "a-v1.1.0", assets: ["com.example.a-1.1.0.flowmodule"]),
        ], in: shared)

        let updates = try await installer.checkForUpdates()
        #expect(try updates == [
            .init(
                id: "com.example.a", version: "1.0.0", newVersion: "1.2.0",
                source: .url(download(shared, tag: "a-v1.2.0", "com.example.a-1.2.0.flowmodule"))
            ),
            .init(
                id: "com.example.b", version: "1.0.0", newVersion: "1.0.1",
                source: .url(download(shared, tag: "b-v1.0.1", "com.example.b-1.0.1.flowmodule"))
            ),
            .init(
                id: "com.example.newer", version: "1.0.0", newVersion: "1.1.0",
                source: .url(download("\(owner)/newer", tag: "v", "com.example.newer-1.1.0.flowmodule"))
            ),
        ])
        #expect(try GitHubStub.requests(of: api(shared, "releases?per_page=100")) == 1)

        try GitHubStub.route(api("\(owner)/gone", "releases?per_page=100"), .init(status: 403))
        await #expect(throws: Failure.httpStatus(403)) { try await installer.checkForUpdates() }
    }

    /// An update installs as any module does, through `prepare`; replacing a module from another source is flagged.
    @Test func updatesThroughPrepare() async throws {
        let repository = repository()
        let first = release(repository, tag: "v1.0.0", assets: ["\(id)-1.0.0.flowmodule"])
        try publish([first], in: repository)
        try await serve(moduleFile(version: "1.0.0"), in: repository, tag: "v1.0.0", asset: "\(id)-1.0.0.flowmodule")
        try await installer.install(installer.prepare(github(repository)).preparation)
        try publish([release(repository, tag: "v1.1.0", assets: ["\(id)-1.1.0.flowmodule"]), first], in: repository)
        try await serve(moduleFile(version: "1.1.0"), in: repository, tag: "v1.1.0", asset: "\(id)-1.1.0.flowmodule")
        let update = try #require(try await installer.checkForUpdates().first)
        guard case .url(let url) = update.source else {
            Issue.record("Not a GitHub update: \(update)")
            return
        }
        let prepared = try await installer.prepare(url)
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

extension ExternalModuleInstaller {
    /// Without the download's progress, which most tests do not check.
    func prepare(_ url: URL) async throws(Failure) -> Prepared {
        try await prepare(url) { _, _ in }
    }
}

/// The progress a download reported, in order.
@MainActor
final class DownloadRecord {
    private(set) var received: [Int64] = []
    private(set) var totals: [Int64?] = []

    func add(_ received: Int64, of total: Int64?) {
        self.received.append(received)
        totals.append(total)
    }
}
