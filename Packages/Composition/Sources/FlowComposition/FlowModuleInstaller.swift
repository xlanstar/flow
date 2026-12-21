import FlowExternal
import FlowModuleAPI
import FlowSettingsAPI
import Foundation

/// `ExternalModuleInstaller` as the app's `ModuleInstaller`: modules do not see `FlowSettingsAPI`
/// (docs/architecture/packages.md#分層).
@MainActor
final class FlowModuleInstaller: ModuleInstaller {
    private let installer: ExternalModuleInstaller

    init(_ installer: ExternalModuleInstaller) {
        self.installer = installer
    }

    func prepare(
        _ url: URL, progress: @escaping @MainActor (ModuleDownloadProgress) -> Void
    ) async throws(ModuleInstallError) -> PreparedModule {
        do {
            return try await PreparedModule(installer.prepare(url) { progress(ModuleDownloadProgress(received: $0, total: $1)) })
        } catch {
            throw ModuleInstallError(error)
        }
    }

    func prepare(
        _ module: CatalogModule, progress: @escaping @MainActor (ModuleDownloadProgress) -> Void
    ) async throws(ModuleInstallError) -> PreparedModule {
        do {
            return try await PreparedModule(installer.prepare(ExternalModuleInstaller.CatalogEntry(module)) {
                progress(ModuleDownloadProgress(received: $0, total: $1))
            })
        } catch {
            throw ModuleInstallError(error)
        }
    }

    func catalog() async throws(ModuleInstallError) -> [CatalogModule] {
        do {
            return try await installer.catalogEntries().map(CatalogModule.init)
        } catch {
            throw ModuleInstallError(error)
        }
    }

    func install(_ module: PreparedModule) throws(ModuleInstallError) {
        do {
            try installer.install(module.preparation)
        } catch {
            throw ModuleInstallError(error)
        }
    }

    func cancel(_ module: PreparedModule) {
        installer.cancel(module.preparation)
    }

    func uninstall(_ id: String) throws(ModuleInstallError) {
        do {
            try installer.uninstall(id)
        } catch {
            throw ModuleInstallError(error)
        }
    }

    func checkForUpdates() async throws(ModuleInstallError) -> [ModuleUpdate] {
        do {
            return try await installer.checkForUpdates().map { update in
                let source: ModuleUpdate.Source = switch update.source {
                case .url(let url): .url(url)
                case .catalog(let entry): .catalog(CatalogModule(entry))
                }
                return ModuleUpdate(id: update.id, version: update.version, newVersion: update.newVersion, source: source)
            }
        } catch {
            throw ModuleInstallError(error)
        }
    }

    func dataFolder(of id: String) -> URL? {
        installer.dataFolder(of: id)
    }
}

extension PreparedModule {
    init(_ module: ExternalModuleInstaller.Prepared) {
        let change: Change = switch module.change {
        case .install: .install
        case .upgrade(let version): .upgrade(from: version)
        case .downgrade(let version): .downgrade(from: version)
        case .reinstall: .reinstall
        }
        self.init(
            preparation: module.preparation,
            id: module.id,
            name: module.name,
            version: module.version,
            source: module.source,
            requires: module.requires,
            codecs: module.codecs,
            schemes: module.schemes,
            runtimes: module.runtimes,
            placement: module.placement,
            change: change,
            hasOtherSourceData: module.hasOtherSourceData,
            replacesOtherSource: module.replacesOtherSource
        )
    }
}

extension CatalogModule {
    init(_ entry: ExternalModuleInstaller.CatalogEntry) {
        self.init(
            id: entry.id,
            name: entry.name,
            summary: entry.summary,
            version: entry.version,
            license: entry.license,
            repository: entry.repository,
            url: entry.url,
            sha256: entry.sha256
        )
    }
}

extension ExternalModuleInstaller.CatalogEntry {
    init(_ module: CatalogModule) {
        self.init(
            id: module.id,
            name: module.name,
            summary: module.summary,
            version: module.version,
            license: module.license,
            repository: module.repository,
            url: module.url,
            sha256: module.sha256
        )
    }
}

extension ModuleInstallError {
    init(_ failure: ExternalModuleInstaller.Failure) {
        self = switch failure {
        case .invalidModule(let reason): .invalidModule(reason)
        case .notPrepared: .notPrepared
        case .notInstalled(let id): .notInstalled(id)
        case .failed(let reason): .failed(reason)
        case .unsupportedURL: .unsupportedURL
        case .noModuleAsset: .noModuleAsset
        case .multipleModules(let ids): .multipleModules(ids)
        case .httpStatus(let status): .httpStatus(status)
        case .network(let reason): .network(reason)
        case .checksumMismatch: .checksumMismatch
        case .cancelled: .cancelled
        }
    }
}
