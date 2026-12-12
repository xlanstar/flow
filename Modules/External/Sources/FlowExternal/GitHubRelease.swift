import FlowModuleFormat
import FlowPlayerAPI
import Foundation

/// A GitHub URL whose `.flowmodule` asset `ExternalModuleInstaller` installs (docs/architecture/modules.md#安裝).
struct GitHubRelease: Sendable {
    enum Reference: Sendable, Equatable {
        /// The latest version of the repository's one module.
        case latest
        case tag(String)
        case asset(URL)
        /// The latest version of the module whose `flowmodule.json` is at `path` (empty: the root) of `ref`.
        case folder(ref: String, path: String)
    }

    /// A release's asset whose name ends in `.flowmodule`.
    struct Asset: Sendable {
        let name: String
        let url: URL

        /// The id of `<id>-<version>.flowmodule`, split at the first `-` that leaves a valid id and version.
        var id: String? {
            let stem = name.dropLast(Self.suffix.count)
            return stem.indices.lazy.filter { stem[$0] == "-" }.map { String(stem[..<$0]) }
                .first { (try? ModuleManifest.checkID($0)) != nil && version(of: $0) != nil }
        }

        /// The version of `<id>-<version>.flowmodule`.
        func version(of id: String) -> SemanticVersion? {
            let stem = name.dropLast(Self.suffix.count)
            guard stem.hasPrefix("\(id)-") else { return nil }
            return SemanticVersion(String(stem.dropFirst(id.count + 1)))
        }

        static let suffix = ".flowmodule"
    }

    /// Lowercased, as GitHub matches them, so a repository is one source however its URL is typed.
    let owner: String
    let repository: String
    let reference: Reference

    /// `https://github.com/<owner>/<repo>`, `…/releases/tag/<tag>`, `…/releases/download/<tag>/<file>.flowmodule`, or
    /// `…/tree/<ref>/<path>`.
    init?(_ url: URL) {
        guard url.scheme?.lowercased() == "https", url.host()?.lowercased() == "github.com" else { return nil }
        let path = Array(url.pathComponents.dropFirst())
        // GitHub's characters for owners and repositories, which keeps the API path theirs.
        let name = { (text: String, extra: String) in
            !text.isEmpty && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || extra.contains($0)) }
        }
        guard path.count >= 2, name(path[0], "-"), name(path[1], "-_."), path[1] != ".", path[1] != ".." else { return nil }
        owner = path[0].lowercased()
        repository = path[1].lowercased()
        let rest = path.dropFirst(2)
        // As git refs allow, so a tag, ref, path, or file cannot climb out of the repository's paths (`..`, `%2F`).
        guard rest.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && !$0.contains("/") }) else { return nil }
        if rest.isEmpty {
            reference = .latest
        } else if rest.starts(with: ["releases", "tag"]), rest.count >= 3 {
            reference = .tag(rest.dropFirst(2).joined(separator: "/"))
        } else if rest.starts(with: ["releases", "download"]), rest.count >= 4,
                  path[path.count - 1].lowercased().hasSuffix(Asset.suffix) {
            reference = .asset(url)
        } else if rest.first == "tree", rest.count >= 2 {
            reference = .folder(ref: rest[rest.startIndex + 1], path: rest.dropFirst(2).joined(separator: "/"))
        } else {
            return nil
        }
    }

    /// The repository a receipt's `github:<owner>/<repo>` names.
    init?(source: String) {
        let prefix = PlayerModule.gitHubSourcePrefix
        guard source.hasPrefix(prefix), let url = URL(string: "https://github.com/\(source.dropFirst(prefix.count))") else { return nil }
        self.init(url)
        guard reference == .latest else { return nil }
    }

    /// `github:<owner>/<repo>`, as the receipt and `PlayerModule.source` record it.
    var source: String {
        "\(PlayerModule.gitHubSourcePrefix)\(owner)/\(repository)"
    }

    /// The `.flowmodule` to download; an asset URL needs no request.
    func assetURL(using session: URLSession) async throws(ExternalModuleInstaller.Failure) -> URL {
        switch reference {
        case .latest:
            return try await Self.onlyModule(in: releasedAssets(using: session))
        case .tag(let tag):
            let release = try await get("releases/tags/\(tag)", using: session)
            let assets = try Self.assets(of: (try? JSONSerialization.jsonObject(with: release)) as? [String: Any])
            // A name not `<id>-<version>.flowmodule` is taken only here, as the release's only one.
            return try assets.count == 1 ? assets[0].url : Self.onlyModule(in: assets)
        case .asset(let url):
            return url
        case .folder(let ref, let path):
            let file = path.isEmpty ? "flowmodule.json" : "\(path)/flowmodule.json"
            let manifest = try await get("contents/\(file)", query: [URLQueryItem(name: "ref", value: ref)], raw: true, using: session)
            let id: String
            do {
                id = try ModuleManifest(json: manifest).id
            } catch {
                throw .invalidModule(error.description)
            }
            guard let latest = try await Self.latest(of: id, in: releasedAssets(using: session)) else { throw .noModuleAsset }
            return latest.asset.url
        }
    }

    /// The `.flowmodule` assets of the repository's 100 most recent releases, without drafts and prereleases.
    func releasedAssets(using session: URLSession) async throws(ExternalModuleInstaller.Failure) -> [Asset] {
        let data = try await get("releases", query: [URLQueryItem(name: "per_page", value: "100")], using: session)
        guard let releases = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
            throw .network("unexpected response from GitHub")
        }
        var assets: [Asset] = []
        for release in releases where release["draft"] as? Bool != true && release["prerelease"] as? Bool != true {
            try assets += Self.assets(of: release)
        }
        return assets
    }

    /// The asset of the newest version named `<id>-<version>.flowmodule`.
    static func latest(of id: String, in assets: [Asset]) -> (asset: Asset, version: SemanticVersion)? {
        assets.compactMap { asset in asset.version(of: id).map { (asset, $0) } }.max { $0.version.precedes($1.version) }
    }

    /// The newest of the assets named `<id>-<version>.flowmodule`, which must all have one id.
    private static func onlyModule(in assets: [Asset]) throws(ExternalModuleInstaller.Failure) -> URL {
        let ids = Set(assets.compactMap(\.id))
        guard ids.count <= 1 else { throw .multipleModules(ids.sorted()) }
        guard let id = ids.first, let latest = latest(of: id, in: assets) else { throw .noModuleAsset }
        return latest.asset.url
    }

    /// Those with an https URL to download.
    private static func assets(of release: [String: Any]?) throws(ExternalModuleInstaller.Failure) -> [Asset] {
        guard let assets = release?["assets"] as? [[String: Any]] else { throw .network("unexpected response from GitHub") }
        return assets.compactMap { asset in
            guard let name = asset["name"] as? String, name.lowercased().hasSuffix(Asset.suffix),
                  let url = (asset["browser_download_url"] as? String).flatMap(URL.init(string:)), url.scheme == "https" else { return nil }
            return Asset(name: name, url: url)
        }
    }

    /// `path` under the repository in the GitHub REST API; `raw` asks for a file's contents.
    private func get(
        _ path: String, query: [URLQueryItem]? = nil, raw: Bool = false, using session: URLSession
    ) async throws(ExternalModuleInstaller.Failure) -> Data {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.github.com"
        components.path = "/repos/\(owner)/\(repository)/\(path)"
        components.queryItems = query
        guard let url = components.url else { throw .unsupportedURL }
        var request = URLRequest(url: url)
        request.setValue(raw ? "application/vnd.github.raw+json" : "application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw Self.failure(error)
        }
        try Self.check(response)
        return data
    }

    /// Downloads `url` to a temporary file, which the caller removes; `progress` as `DownloadProgressReporter` tells it.
    static func download(
        _ url: URL, using session: URLSession, progress: @escaping @MainActor (Int64, Int64?) -> Void
    ) async throws(ExternalModuleInstaller.Failure) -> URL {
        let file: URL
        let response: URLResponse
        do {
            (file, response) = try await session.download(for: URLRequest(url: url), delegate: DownloadProgressReporter(progress))
        } catch {
            throw failure(error)
        }
        do {
            try check(response)
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
        return file
    }

    private static func check(_ response: URLResponse) throws(ExternalModuleInstaller.Failure) {
        if let status = (response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(status) { throw .httpStatus(status) }
    }

    private static func failure(_ error: any Error) -> ExternalModuleInstaller.Failure {
        if error is CancellationError || (error as? URLError)?.code == .cancelled { return .cancelled }
        return .network(error.localizedDescription)
    }
}
