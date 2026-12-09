import FlowExternal
import FlowModuleAPI
import FlowSettingsAPI
import Foundation

/// `ExternalModuleInstaller` as the app's `ModuleInstaller`. `FlowExternal` does not see `FlowSettingsAPI`: that -Osize
/// target would link before the engine's -O code (docs/architecture/packages.md#最佳化等級).
@MainActor
final class FlowModuleInstaller: ModuleInstaller {
    private let installer: ExternalModuleInstaller

    init(_ installer: ExternalModuleInstaller) {
        self.installer = installer
    }

    func prepare(_ file: URL) async throws(ModuleInstallError) -> PreparedModule {
        do {
            return try await PreparedModule(installer.prepare(file))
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
}

extension PreparedModule {
    init(_ module: ExternalModuleInstaller.Prepared) {
        let placement: Placement = switch module.placement {
        case .first: .first
        case .last: .last
        case .before(let id): .before(id)
        case .after(let id): .after(id)
        }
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
            placement: placement,
            change: change,
            hasOtherSourceData: module.hasOtherSourceData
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
        }
    }
}
