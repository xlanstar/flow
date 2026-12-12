import CommonCrypto
import Darwin
import FlowDiagnostics
public import FlowModuleAPI
import FlowModuleFormat
public import FlowPlayerAPI
public import Foundation
import os

/// Installs `.flowmodule` files, from disk or GitHub, into `Installed Modules/` (docs/architecture/modules.md#安裝):
/// extracted to `.staging/<pid>-<preparation>.bundle/` and checked, then renamed to `<id>/<version>/` with a receipt. The composition
/// root offers it to the app as `ModuleInstaller`, whose fields and errors these mirror.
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

    /// An installed module with a newer `<id>-<version>.flowmodule` in its repository's releases.
    public struct Update: Sendable, Equatable {
        public let id: String
        public let version: String
        public let newVersion: String
        /// The release's `.flowmodule` asset, for `prepare(_:progress:)`.
        public let url: URL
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
    private var staged: [UUID: Staged] = [:]

    /// - Parameters:
    ///   - storage: Where `ModuleContext.storage` keeps each module's data, `Modules/`; `nil` if modules have none.
    ///   - isAdded: Whether the module with the id is added, as a placement next to it needs.
    ///   - didInstall: Adds the module installed, or retires the one with its id added already.
    ///   - didUninstall: Retires the module with the id.
    ///   - session: Asks GitHub and downloads.
    public init(
        installed: InstalledModules,
        storage: URL?,
        isAdded: @escaping @MainActor (String) -> Bool,
        didInstall: @escaping @MainActor (ExternalModule) -> Void,
        didUninstall: @escaping @MainActor (String) -> Void,
        session: URLSession = .shared
    ) {
        self.installed = installed
        self.storage = storage
        self.isAdded = isAdded
        self.didInstall = didInstall
        self.didUninstall = didUninstall
        self.session = session
    }

    /// Extracts and checks the `.flowmodule` at a file URL, or one a GitHub URL names (`GitHubRelease`), downloaded,
    /// into `.staging/`. Cancelling the task stops the download. `progress` gets the bytes downloaded and expected (`nil`
    /// while unknown) at most every 100 ms and once complete, and nothing for a file.
    public func prepare(
        _ url: URL, progress: @escaping @MainActor (_ received: Int64, _ total: Int64?) -> Void
    ) async throws(Failure) -> Prepared {
        if url.isFileURL { return try await prepare(url, source: PlayerModule.fileSource) }
        guard let release = GitHubRelease(url) else { throw .unsupportedURL }
        let asset = try await release.assetURL(using: session)
        let file = try await GitHubRelease.download(asset, using: session, progress: progress)
        defer { try? FileManager.default.removeItem(at: file) }
        guard !Task.isCancelled else { throw .cancelled }
        return try await prepare(file, source: release.source)
    }

    /// Asks GitHub for the releases of each repository modules were installed from, once per repository, and offers the
    /// newest `<id>-<version>.flowmodule` of each module. A repository not found, or without such an asset for a module,
    /// offers no update.
    public func checkForUpdates() async throws(Failure) -> [Update] {
        var assets: [String: [GitHubRelease.Asset]] = [:]
        var updates: [Update] = []
        for (id, receipt) in installed.receipts() {
            guard let active = receipt.active, let repository = receipt.source.flatMap(GitHubRelease.init(source:)) else { continue }
            if assets[repository.source] == nil {
                do {
                    assets[repository.source] = try await repository.releasedAssets(using: session)
                } catch {
                    guard case .httpStatus(404) = error else { throw error }
                    FlowLog.modules.failure(.default, "checking \(repository.source) for updates", error)
                    assets[repository.source] = []
                }
            }
            guard let latest = GitHubRelease.latest(of: id, in: assets[repository.source] ?? []) else {
                FlowLog.modules.publish(.default, "checking \(id) for updates: no \(id)-<version>.flowmodule in \(repository.source)")
                continue
            }
            guard active.precedes(latest.version) else { continue }
            updates.append(Update(id: id, version: active.description, newVersion: latest.version.description, url: latest.asset.url))
        }
        return updates
    }

    /// `source` goes into the receipt and `PlayerModule.source`.
    private func prepare(_ file: URL, source: String) async throws(Failure) -> Prepared {
        let preparation = UUID()
        let (bundle, sha256) = try await Self.stage(file, at: installed.stagingEntry(preparation))
        let manifest = bundle.manifest
        let neighbor: String? = switch manifest.placement {
        case .before(let id), .after(let id): id
        case .first, .last: nil
        }
        // Adding it would fail now and at every launch.
        if let neighbor, !isAdded(neighbor) {
            try? FileManager.default.removeItem(at: bundle.url)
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

    /// Extracts `file` to `destination` and checks it, off the main actor: ditto, reading binaries, and checking
    /// signatures take a while. Returns the bundle and the file's SHA-256.
    @concurrent
    private nonisolated static func stage(_ file: URL, at destination: URL) async throws(Failure) -> (ModuleBundle, String) {
        // Hashing a large file takes about as long as extracting it.
        async let digest = Result { try sha256(of: file) }
        let bundle = Result { () throws(Failure) in try extract(file, to: destination) }
        switch await digest {
        case .success(let sha256):
            return try (bundle.get(), sha256)
        case .failure(let error):
            try? FileManager.default.removeItem(at: destination)
            throw .failed(error.localizedDescription)
        }
    }

    private nonisolated static func extract(_ file: URL, to destination: URL) throws(Failure) -> ModuleBundle {
        do {
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            throw .failed(error.localizedDescription)
        }
        do {
            try ModuleArchive.extract(file, to: destination)
            let bundle = try ModuleBundle(at: destination)
            try bundle.validate(for: .flow)
            assessCode(of: bundle)
            return bundle
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw .invalidModule(error.description)
        }
    }

    /// Asks library validation about each dylib, as dyld does before mapping one, so that the system assesses the new
    /// bundle here, off the main actor: the first `dlopen` waits for that (25 ms, 330 ms with 64 MiB of resources), and
    /// it would run when the module activates. The system keeps the assessment, also once renamed; the answer is not
    /// needed.
    private nonisolated static func assessCode(of bundle: ModuleBundle) {
        for file in bundle.imageFiles() {
            let path = file.path(percentEncoded: false)
            // Not while quarantined, which `install` removes.
            guard getxattr(path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) < 0 else { continue }
            let descriptor = open(path, O_RDONLY | O_CLOEXEC)
            guard descriptor >= 0 else { continue }
            // At 0 also for a universal file, whose arm64 slice dyld names: the system assesses the file either way.
            var check = fchecklv_t(lv_file_start: 0, lv_error_message_size: 0, lv_error_message: nil)
            _ = fcntl(descriptor, F_CHECK_LV, &check)
            close(descriptor)
        }
    }

    /// Lowercase hex, read in chunks.
    private nonisolated static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var context = CC_SHA256_CTX()
        CC_SHA256_Init(&context)
        // Each chunk's Data is autoreleased: without a pool per chunk, the whole file stays in memory.
        while let chunk = try autoreleasepool(invoking: { try handle.read(upToCount: 1 << 20) }), !chunk.isEmpty {
            chunk.withUnsafeBytes { _ = CC_SHA256_Update(&context, $0.baseAddress, CC_LONG($0.count)) }
        }
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        CC_SHA256_Final(&digest, &context)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Gatekeeper may refuse quarantined code that is not notarized when `dlopen` loads it.
    private static func removeQuarantine(under root: URL) {
        var urls = [root]
        if let items = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) {
            for case let url as URL in items {
                urls.append(url)
            }
        }
        for url in urls {
            removexattr(url.path(percentEncoded: false), "com.apple.quarantine", XATTR_NOFOLLOW)
        }
    }
}
