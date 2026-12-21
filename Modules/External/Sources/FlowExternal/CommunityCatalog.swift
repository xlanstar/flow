import FlowDiagnostics
import FlowModuleFormat
public import Foundation
import os

/// Community Modules' list, `https://flow.lanstar.dev/modules.json` (docs/architecture/modules.md#community-modules):
/// revalidated by its ETag, and cached for when it cannot be reached.
public struct CommunityCatalog: Sendable {
    public static let defaultURL = URL(string: "https://flow.lanstar.dev/modules.json")!

    /// `~/Library/Caches/dev.lanstar.flow/`: fetched again when purged.
    public static var defaultCacheDirectory: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appending(path: "dev.lanstar.flow", directoryHint: .isDirectory)
    }

    let url: URL
    /// Holds `modules.json` and its `modules.json.etag`; `nil` caches nothing.
    let cacheDirectory: URL?

    public init(url: URL = Self.defaultURL, cacheDirectory: URL? = Self.defaultCacheDirectory) {
        self.url = url
        self.cacheDirectory = cacheDirectory
    }

    private var cacheFile: URL? {
        cacheDirectory?.appending(path: "modules.json")
    }

    private var tagFile: URL? {
        cacheDirectory?.appending(path: "modules.json.etag")
    }

    /// The list; the cached copy when the server answers 304, or when it fails and there is a copy. Entries that do
    /// not read are logged and left out.
    func load(using session: URLSession) async throws(ExternalModuleInstaller.Failure) -> ModuleCatalog {
        let cached = cacheFile.flatMap { try? Data(contentsOf: $0) }
        do {
            let catalog = try await fetch(cached: cached, using: session)
            for problem in catalog.problems {
                FlowLog.modules.publish(.default, "Community Modules: \(problem)")
            }
            return catalog
        } catch {
            guard let cached, let catalog = try? ModuleCatalog(json: cached) else { throw error }
            FlowLog.modules.failure(.default, "loading Community Modules; using the cached copy", error)
            return catalog
        }
    }

    private func fetch(cached: Data?, using session: URLSession) async throws(ExternalModuleInstaller.Failure) -> ModuleCatalog {
        // Revalidated here, not by URLCache, whose copy may be purged apart from this one.
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        if cached != nil, let tag = tagFile.flatMap({ try? String(contentsOf: $0, encoding: .utf8) }) {
            request.setValue(tag, forHTTPHeaderField: "If-None-Match")
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw ModuleDownload.failure(error)
        }
        let http = response as? HTTPURLResponse
        if http?.statusCode == 304, let cached {
            do {
                return try ModuleCatalog(json: cached)
            } catch {
                throw .network("Community Modules: \(error)")
            }
        }
        try ModuleDownload.check(response)
        let catalog: ModuleCatalog
        do {
            catalog = try ModuleCatalog(json: data)
        } catch {
            throw .network("Community Modules: \(error)")
        }
        store(data, tag: http?.value(forHTTPHeaderField: "ETag"))
        return catalog
    }

    private func store(_ data: Data, tag: String?) {
        guard let cacheDirectory, let cacheFile, let tagFile else { return }
        do {
            try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            try data.write(to: cacheFile, options: .atomic)
            if let tag {
                try Data(tag.utf8).write(to: tagFile, options: .atomic)
            } else {
                try? FileManager.default.removeItem(at: tagFile)
            }
        } catch {
            FlowLog.modules.failure(.default, "caching Community Modules", error)
        }
    }
}
