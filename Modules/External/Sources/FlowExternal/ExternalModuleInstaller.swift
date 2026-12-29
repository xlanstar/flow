import FlowDiagnostics
public import FlowModuleAPI
import FlowModuleFormat
public import FlowPlayerAPI
public import Foundation
import os

/// Installs `.flowmodule` files, from disk, GitHub, or Community Modules, into `Installed Modules/`
/// (docs/architecture/modules.md#installation): extracted to `.staging/<pid>-<preparation>.bundle/` and checked, then renamed to
/// `<id>/<version>/` with a receipt. The composition root offers it to the app as `ModuleInstaller`, whose fields and
/// errors these mirror.
@MainActor
public final class ExternalModuleInstaller {
    /// A checked module waiting for `install(_:)` or `cancel(_:)`.
    public struct Prepared: Sendable {
        public let preparation: UUID
        public let id: String
        public let name: String
        public let version: String
        public let source: String
        public let requires: [String]
        public let codecs: [String]
        public let schemes: [String]
        public let runtimes: [String]
        public let placement: ModulePlacement
        public let change: Change
        /// `Modules/<id>/` holds files and the receipt names another source, or none.
        public let hasOtherSourceData: Bool
        /// A version from another source is installed.
        public let replacesOtherSource: Bool
    }

    /// What installing does to the version installed now.
    public enum Change: Sendable, Equatable {
        case install
        case upgrade(from: String)
        case downgrade(from: String)
        case reinstall
    }

    /// Details in English.
    public enum Failure: Error, Sendable, Equatable, CustomStringConvertible {
        case invalidModule(String)
        case notPrepared
        case notInstalled(String)
        case failed(String)
        case unsupportedURL
        case noModuleAsset
        case multipleModules([String])
        case httpStatus(Int)
        case network(String)
        case checksumMismatch
        case cancelled

        public var description: String {
            switch self {
            case .invalidModule(let reason): "invalid module: \(reason)"
            case .notPrepared: "not prepared"
            case .notInstalled(let id): "\(id) is not installed"
            case .failed(let reason), .network(let reason): reason
            case .unsupportedURL: "not a file or GitHub URL"
            case .noModuleAsset: "no .flowmodule asset named <id>-<version>.flowmodule"
            case .multipleModules(let ids): "more than one module: \(ids.joined(separator: ", "))"
            case .httpStatus(let status): "HTTP \(status)"
            case .checksumMismatch: "the download's SHA-256 is not the one Community Modules lists"
            case .cancelled: "cancelled"
            }
        }
    }

    /// A module `prepare` extracted.
    private struct Staged {
        var bundle: ModuleBundle
        var source: String
        var sha256: String
    }

    private let installed: InstalledModules
    private let storage: URL?
    private let isAdded: @MainActor (String) -> Bool
    private let didInstall: @MainActor (ExternalModule) -> Void
    private let didUninstall: @MainActor (String) -> Void
    private let session: URLSession
    private let catalog: CommunityCatalog
    private var staged: [UUID: Staged] = [:]

    /// - Parameters:
    ///   - storage: Where `ModuleContext.storage` keeps each module's data, `Modules/`; `nil` if modules have none.
    ///   - isAdded: Whether the module with the id is added, as a placement next to it needs.
    ///   - didInstall: Adds the module installed, or retires the one with its id added already.
    ///   - didUninstall: Retires the module with the id.
    ///   - session: Asks GitHub and Community Modules, and downloads.
    ///   - catalog: Where Community Modules comes from.
    public init(
        installed: InstalledModules,
        storage: URL?,
        isAdded: @escaping @MainActor (String) -> Bool,
        didInstall: @escaping @MainActor (ExternalModule) -> Void,
        didUninstall: @escaping @MainActor (String) -> Void,
        session: URLSession = .shared,
        catalog: CommunityCatalog = CommunityCatalog()
    ) {
        self.installed = installed
        self.storage = storage
        self.isAdded = isAdded
        self.didInstall = didInstall
        self.didUninstall = didUninstall
        self.session = session
        self.catalog = catalog
    }

    /// Extracts and checks the `.flowmodule` at a file URL, or one a GitHub URL names (`GitHubRelease`), downloaded,
    /// into `.staging/`. Cancelling the task stops the download. `progress` gets the bytes downloaded and expected (`nil`
    /// while unknown) at most every 100 ms and once complete, and nothing for a file.
    public func prepare(
        _ url: URL, progress: @escaping @MainActor (_ received: Int64, _ total: Int64?) -> Void
    ) async throws(Failure) -> Prepared {
        if url.isFileURL { return try await prepare(file: url, source: PlayerModule.fileSource) }
        guard let release = GitHubRelease(url) else { throw .unsupportedURL }
        return try await prepare(download: release.assetURL(using: session), source: release.source, progress: progress)
    }

    /// Downloads `module`'s `.flowmodule` as `prepare(_:progress:)` does a GitHub URL; extracts it only if its SHA-256 is
    /// the one Community Modules pins, and checks that it is the module and version listed.
    public func prepare(
        _ module: CatalogModule, progress: @escaping @MainActor (_ received: Int64, _ total: Int64?) -> Void
    ) async throws(Failure) -> Prepared {
        try await prepare(download: module.url, source: PlayerModule.catalogSource, listed: module, progress: progress)
    }

    private func prepare(
        download url: URL, source: String, listed: CatalogModule? = nil, progress: @escaping @MainActor (Int64, Int64?) -> Void
    ) async throws(Failure) -> Prepared {
        let file = try await ModuleDownload.download(url, using: session, progress: progress)
        defer { try? FileManager.default.removeItem(at: file) }
        guard !Task.isCancelled else { throw .cancelled }
        return try await prepare(file: file, source: source, listed: listed)
    }

    /// `source` goes into the receipt and `PlayerModule.source`; a module `listed` in Community Modules must be the file,
    /// id, and version listed.
    private func prepare(file: URL, source: String, listed: CatalogModule? = nil) async throws(Failure) -> Prepared {
        let preparation = UUID()
        let (bundle, sha256) = try await Self.stage(file, at: installed.stagingEntry(preparation), sha256: listed?.sha256)
        let manifest = bundle.manifest
        // Only if refused below.
        defer { if staged[preparation] == nil { try? FileManager.default.removeItem(at: bundle.url) } }
        if let listed, manifest.id != listed.id || manifest.version.description != listed.version {
            throw .invalidModule("Community Modules lists \(listed.id) \(listed.version), not \(manifest.id) \(manifest.version)")
        }
        let neighbor: String? = switch manifest.placement {
        case .before(let id), .after(let id): id
        case .first, .last: nil
        }
        // Adding it would fail now and at every launch.
        if let neighbor, !isAdded(neighbor) {
            throw .invalidModule("placement names \(neighbor), which is not added")
        }
        staged[preparation] = Staged(bundle: bundle, source: source, sha256: sha256)
        let receipt = try? ModuleReceipt(contentsOf: receiptURL(of: manifest.id))
        let change: Change = switch receipt?.active {
        case nil: .install
        case let active? where active.precedes(manifest.version): .upgrade(from: active.description)
        case let active? where manifest.version.precedes(active): .downgrade(from: active.description)
        case .some: .reinstall
        }
        return Prepared(
            preparation: preparation,
            id: manifest.id,
            name: manifest.name,
            version: manifest.version.description,
            source: source,
            requires: manifest.requires,
            codecs: manifest.provides.codecs,
            schemes: manifest.provides.schemes,
            runtimes: manifest.provides.runtimes,
            placement: ModulePlacement(manifest.placement),
            change: change,
            hasOtherSourceData: receipt?.source != source && hasData(manifest.id),
            replacesOtherSource: receipt?.active != nil && receipt?.source != source
        )
    }

    /// Community Modules whose ABI this Flow loads, in the list's order.
    public func catalogModules() async throws(Failure) -> [CatalogModule] {
        try await catalog.entries(using: session).map(CatalogModule.init)
    }

    /// Asks GitHub for the releases of each repository modules were installed from and offers the newest
    /// `<id>-<version>.flowmodule` of each module, and offers those installed from Community Modules the version it lists,
    /// each if newer. A repository not found, or without such an asset for a module, offers no update.
    public func checkForUpdates() async throws(Failure) -> [ModuleUpdate] {
        // Each repository, and the list, is asked once, and only if a module is from it.
        var released: [String: [GitHubRelease.Asset]] = [:]
        var listed: [ModuleCatalog.Entry]?
        var updates: [ModuleUpdate] = []
        for (id, receipt) in installed.receipts() {
            guard let active = receipt.active else { continue }
            let latest: (version: SemanticVersion, source: ModuleUpdate.Source)?
            if receipt.source == PlayerModule.catalogSource {
                let entries = if let listed { listed } else { try await catalog.entries(using: session) }
                listed = entries
                latest = entries.first { $0.id == id }.map { ($0.version, .catalog(CatalogModule($0))) }
            } else if let repository = receipt.source.flatMap(GitHubRelease.init(source:)) {
                let assets = if let known = released[repository.source] { known } else { try await releasedAssets(of: repository) }
                released[repository.source] = assets
                latest = GitHubRelease.latest(of: id, in: assets).map { ($0.version, .url($0.asset.url)) }
                if latest == nil {
                    FlowLog.modules.publish(.default, "checking \(id) for updates: no \(id)-<version>.flowmodule in \(repository.source)")
                }
            } else {
                continue
            }
            guard let latest, active.precedes(latest.version) else { continue }
            updates.append(ModuleUpdate(id: id, version: active.description, newVersion: latest.version.description, source: latest.source))
        }
        return updates
    }

    /// None for a repository not found, which must not stop the check of the others.
    private func releasedAssets(of repository: GitHubRelease) async throws(Failure) -> [GitHubRelease.Asset] {
        do {
            return try await repository.releasedAssets(using: session)
        } catch {
            guard error == .httpStatus(404) else { throw error }
            FlowLog.modules.failure(.default, "checking \(repository.source) for updates", error)
            return []
        }
    }

    /// Moves the module of `preparation` into place, then tells `didInstall`.
    public func install(_ preparation: UUID) throws(Failure) {
        guard let staged = staged.removeValue(forKey: preparation) else { throw .notPrepared }
        let manifest = staged.bundle.manifest
        let target = installed.folder(of: manifest.id).appending(path: manifest.version.description, directoryHint: .isDirectory)
        let files = FileManager.default
        // Left only if moving it failed.
        defer { try? files.removeItem(at: staged.bundle.url) }
        Self.removeQuarantine(under: staged.bundle.url)
        var replaced: URL?
        do {
            try files.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if files.fileExists(atPath: target.path(percentEncoded: false)) {
                // The same version again, which may be loaded: it goes with the cleanup after this run.
                let aside = installed.stagingEntry()
                try files.moveItem(at: target, to: aside)
                replaced = aside
            }
            try files.moveItem(at: staged.bundle.url, to: target)
        } catch {
            if let replaced { try? files.moveItem(at: replaced, to: target) }
            throw .failed(error.localizedDescription)
        }
        let previous = try? ModuleReceipt(contentsOf: receiptURL(of: manifest.id))
        do {
            let added = previous?.active == nil ? Date.now : previous?.added
            try ModuleReceipt(active: manifest.version, source: staged.source, sha256: staged.sha256, added: added)
                .write(to: receiptURL(of: manifest.id))
        } catch {
            // Not the active version: nothing would list it, nor remove it without a receipt.
            if previous?.active != manifest.version { try? files.removeItem(at: target) }
            throw .failed(error.localizedDescription)
        }
        let bundle: ModuleBundle
        do {
            bundle = try ModuleBundle(at: target)
        } catch {
            throw .invalidModule(error.description)
        }
        didInstall(installed.module(bundle, source: staged.source))
    }

    /// Removes the files of `preparation`.
    public func cancel(_ preparation: UUID) {
        guard let staged = staged.removeValue(forKey: preparation) else { return }
        try? FileManager.default.removeItem(at: staged.bundle.url)
    }

    /// Tells `didUninstall`, then removes the active version; the receipt keeps the source.
    public func uninstall(_ id: String) throws(Failure) {
        // An id is one path component, so this stays inside `Installed Modules/`.
        guard (try? ModuleManifest.checkID(id)) != nil, let receipt = try? ModuleReceipt(contentsOf: receiptURL(of: id)),
              let active = receipt.active else { throw .notInstalled(id) }
        didUninstall(id)
        do {
            // The receipt first: a version left behind is not active, so the next launch removes it.
            try ModuleReceipt(source: receipt.source).write(to: receiptURL(of: id))
            try FileManager.default.removeItem(at: installed.folder(of: id).appending(path: active.description, directoryHint: .isDirectory))
        } catch {
            throw .failed(error.localizedDescription)
        }
    }

    /// `Modules/<id>/`, if it exists.
    public func dataFolder(of id: String) -> URL? {
        guard let storage, (try? ModuleManifest.checkID(id)) != nil else { return nil }
        let folder = storage.appending(path: id, directoryHint: .isDirectory)
        return FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) ? folder : nil
    }

    private func receiptURL(of id: String) -> URL {
        installed.folder(of: id).appending(path: ModuleReceipt.fileName)
    }

    /// The module's data folder, `Modules/<id>/`, holds files.
    private func hasData(_ id: String) -> Bool {
        guard let storage else { return false }
        let items = try? FileManager.default.contentsOfDirectory(atPath: storage.appending(path: id).path(percentEncoded: false))
        return items?.isEmpty == false
    }
}
