import FlowDiagnostics
import FlowModuleFormat
import FlowPlayerAPI
public import Foundation
import os

/// Community Modules' list, `https://flow.lanstar.dev/modules.json` (docs/architecture/modules.md#community-modules):
/// revalidated by its ETag, and cached for when it cannot be reached.
public struct CommunityCatalog: Sendable {
    public static let defaultURL = URL(string: "https://flow.lanstar.dev/modules.json")!

    /// `~/Library/Caches/dev.lanstar.flow/community-modules`: fetched again when purged.
    public static var defaultCacheFile: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appending(path: "dev.lanstar.flow/community-modules", directoryHint: .notDirectory)
    }

    let url: URL
    /// The ETag, empty if none, on a line of its own, then the list: in one file, so neither goes with another's.
    /// `nil` caches nothing.
    let cacheFile: URL?

    public init(url: URL = Self.defaultURL, cacheFile: URL? = Self.defaultCacheFile) {
        self.url = url
        self.cacheFile = cacheFile
    }

    /// The modules listed whose ABI this Flow loads; from the cached copy when the server answers 304, or when it fails
    /// and there is a copy. Entries that do not read are logged and left out.
    func entries(using session: URLSession) async throws(ExternalModuleInstaller.Failure) -> [ModuleCatalog.Entry] {
        let cached = cached()
        let list: ModuleCatalog
        do {
            list = try await fetch(cachedTag: cached?.tag, using: session)
        } catch {
            guard let cached, error != .cancelled else { throw error }
            if error != .httpStatus(304) {
                FlowLog.modules.failure(.default, "loading Community Modules; using the cached copy", error)
            }
            list = cached.list
        }
        for problem in list.problems {
            FlowLog.modules.publish(.default, "Community Modules: \(problem)")
        }
        let abis = HostSupport.flow.abiMajors
        return list.modules.filter { abis.contains($0.abi) }
    }

    /// The list from the server, then cached; throws `.httpStatus(304)` if it is still the one of `cachedTag`.
    private func fetch(cachedTag: String?, using session: URLSession) async throws(ExternalModuleInstaller.Failure) -> ModuleCatalog {
        // Revalidated here, not by URLCache, whose copy may be purged apart from this one.
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        if let cachedTag, !cachedTag.isEmpty { request.setValue(cachedTag, forHTTPHeaderField: "If-None-Match") }
        let (body, tag) = try await ModuleDownload.data(for: request, using: session)
        let list: ModuleCatalog
        do {
            list = try ModuleCatalog(json: body)
        } catch {
            throw .network("Community Modules: \(error)")
        }
        store(body, tag: tag)
        return list
    }

    /// `nil` unless the list reads: revalidating one that does not would keep it.
    private func cached() -> (tag: String, list: ModuleCatalog)? {
        guard let cacheFile, let data = try? Data(contentsOf: cacheFile), let lineEnd = data.firstIndex(of: UInt8(ascii: "\n")),
              let list = try? ModuleCatalog(json: data[(lineEnd + 1)...]) else { return nil }
        return (String(decoding: data[..<lineEnd], as: UTF8.self), list)
    }

    private func store(_ body: Data, tag: String?) {
        guard let cacheFile else { return }
        do {
            try FileManager.default.createDirectory(at: cacheFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (Data("\(tag ?? "")\n".utf8) + body).write(to: cacheFile, options: .atomic)
        } catch {
            FlowLog.modules.failure(.default, "caching Community Modules", error)
        }
    }
}

extension CatalogModule {
    init(_ entry: ModuleCatalog.Entry) {
        self.init(
            id: entry.id,
            name: entry.name,
            summary: entry.description,
            version: entry.version.description,
            license: entry.license,
            repository: entry.repository,
            url: entry.url,
            sha256: entry.sha256
        )
    }
}
