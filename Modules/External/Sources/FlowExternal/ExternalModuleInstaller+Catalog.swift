import FlowModuleFormat
import FlowPlayerAPI
public import Foundation

/// Installing and updating from Community Modules (docs/architecture/modules.md#community-modules).
extension ExternalModuleInstaller {
    /// A module of Community Modules (docs/architecture/modules.md#community-modules) that this Flow loads.
    public struct CatalogEntry: Sendable, Equatable {
        public let id: String
        public let name: String
        public let summary: String
        public let version: String
        public let license: String
        public let repository: URL
        public let url: URL
        /// Of the `.flowmodule`, lowercase hex.
        public let sha256: String

        public init(id: String, name: String, summary: String, version: String, license: String, repository: URL, url: URL, sha256: String) {
            self.id = id
            self.name = name
            self.summary = summary
            self.version = version
            self.license = license
            self.repository = repository
            self.url = url
            self.sha256 = sha256
        }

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

    /// Downloads `entry`'s `.flowmodule` as `prepare(_:progress:)` does a GitHub URL; extracts it only if its SHA-256 is
    /// the one the list pins, and checks that it is the module and version listed.
    public func prepare(
        _ entry: CatalogEntry, progress: @escaping @MainActor (_ received: Int64, _ total: Int64?) -> Void
    ) async throws(Failure) -> Prepared {
        let file = try await ModuleDownload.download(entry.url, using: session, progress: progress)
        defer { try? FileManager.default.removeItem(at: file) }
        guard !Task.isCancelled else { throw .cancelled }
        return try await prepare(file, source: PlayerModule.catalogSource, listed: entry)
    }

    /// Community Modules whose ABI this Flow loads, in the list's order.
    public func catalogEntries() async throws(Failure) -> [CatalogEntry] {
        let abis = HostSupport.flow.abiMajors
        return try await catalog.load(using: session).modules.filter { abis.contains($0.abi) }.map(CatalogEntry.init)
    }

    /// The update Community Modules, read into `listed` once per check, offers the module `id` installed from it.
    func catalogUpdate(of id: String, from active: SemanticVersion, listed: inout [CatalogEntry]?) async throws(Failure) -> Update? {
        if listed == nil { listed = try await catalogEntries() }
        guard let entry = listed?.first(where: { $0.id == id }), let version = SemanticVersion(entry.version), active.precedes(version)
        else { return nil }
        return Update(id: id, version: active.description, newVersion: entry.version, source: .catalog(entry))
    }
}
