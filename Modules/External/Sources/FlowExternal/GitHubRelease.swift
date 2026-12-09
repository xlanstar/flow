import FlowPlayerAPI
import Foundation

/// A release on GitHub whose `.flowmodule` asset `ExternalModuleInstaller` installs (docs/architecture/modules.md#安裝).
struct GitHubRelease: Sendable {
    enum Reference: Sendable, Equatable {
        case latest
        case tag(String)
        case asset(tag: String, URL)
    }

    /// A release's `.flowmodule` asset.
    struct Asset: Sendable {
        let tag: String
        let url: URL
    }

    /// Lowercased, as GitHub matches them, so a repository is one source however its URL is typed.
    let owner: String
    let repository: String
    let reference: Reference

    /// `https://github.com/<owner>/<repo>`, `…/releases/tag/<tag>`, or `…/releases/download/<tag>/<file>.flowmodule`.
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
        // As git refs allow, so a tag or file cannot climb out of the repository's paths (`..`, `%2F`).
        guard rest.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && !$0.contains("/") }) else { return nil }
        if rest.isEmpty {
            reference = .latest
        } else if rest.starts(with: ["releases", "tag"]), rest.count >= 3 {
            reference = .tag(rest.dropFirst(2).joined(separator: "/"))
        } else if rest.starts(with: ["releases", "download"]), rest.count >= 4, path[path.count - 1].lowercased().hasSuffix(".flowmodule") {
            reference = .asset(tag: rest.dropFirst(2).dropLast().joined(separator: "/"), url)
        } else {
            return nil
        }
    }

    /// The latest release of the repository a receipt's `github:<owner>/<repo>` names.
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

    /// The release's only asset whose name ends in `.flowmodule`, from the GitHub REST API; an asset URL needs no request.
    func asset(using session: URLSession) async throws(ExternalModuleInstaller.Failure) -> Asset {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.github.com"
        switch reference {
        case .latest: components.path = "/repos/\(owner)/\(repository)/releases/latest"
        case .tag(let tag): components.path = "/repos/\(owner)/\(repository)/releases/tags/\(tag)"
        case .asset(let tag, let url): return Asset(tag: tag, url: url)
        }
        guard let url = components.url else { throw .unsupportedURL }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw Self.failure(error)
        }
        try Self.check(response)
        let release = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard let tag = release?["tag_name"] as? String, let assets = release?["assets"] as? [[String: Any]] else {
            throw .network("unexpected response from GitHub")
        }
        let modules = assets.compactMap { asset -> (name: String, url: String)? in
            guard let name = asset["name"] as? String, name.lowercased().hasSuffix(".flowmodule") else { return nil }
            return (name, asset["browser_download_url"] as? String ?? "")
        }
        guard let module = modules.first else { throw .noModuleAsset }
        guard modules.count == 1 else { throw .multipleModuleAssets(modules.map(\.name)) }
        guard let download = URL(string: module.url), download.scheme == "https" else {
            throw .network("asset URL is not https: \(module.url)")
        }
        return Asset(tag: tag, url: download)
    }

    /// Downloads `url` to a temporary file, which the caller removes.
    static func download(_ url: URL, using session: URLSession) async throws(ExternalModuleInstaller.Failure) -> URL {
        let file: URL
        let response: URLResponse
        do {
            (file, response) = try await session.download(from: url)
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
