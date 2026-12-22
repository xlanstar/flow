public import Foundation

/// An installed module with a newer version where it came from, which `ModuleInstaller` then prepares.
public struct ModuleUpdate: Sendable, Equatable {
    /// What to prepare.
    public enum Source: Sendable, Equatable {
        /// A GitHub release's `.flowmodule` asset, for `prepare(_:progress:)`.
        case url(URL)
        /// The version Community Modules lists, for `prepare(_:progress:)`.
        case catalog(CatalogModule)
    }

    public let id: String
    /// Installed now.
    public let version: String
    /// The newest `<id>-<version>.flowmodule` on GitHub, or Community Modules' version.
    public let newVersion: String
    public let source: Source

    public init(id: String, version: String, newVersion: String, source: Source) {
        self.id = id
        self.version = version
        self.newVersion = newVersion
        self.source = source
    }
}
