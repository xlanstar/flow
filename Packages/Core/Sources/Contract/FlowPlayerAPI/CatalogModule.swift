public import Foundation

/// A module of Community Modules (docs/architecture/modules.md#community-modules), pinned to one version by the
/// SHA-256 of its `.flowmodule`.
public struct CatalogModule: Sendable, Equatable, Identifiable {
    /// As `PlayerModule.id`.
    public let id: String
    public let name: String
    /// One sentence, in English.
    public let summary: String
    /// SemVer.
    public let version: String
    /// SPDX license expression.
    public let license: String
    public let repository: URL
    /// The `.flowmodule` to download.
    public let url: URL
    /// Of the `.flowmodule` file, lowercase hex.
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
}
