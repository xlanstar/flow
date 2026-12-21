import FlowPlayerAPI
public import FlowSettingsAPI
public import Foundation
import Observation

/// The Modules page's installs, updates, and uninstalls through `ModuleInstaller` (docs/architecture/modules.md#安裝),
/// and Community Modules: `prepare(_:)` checks a module, which installs once the user confirms. The app makes it, so a `.flowmodule` opened
/// in Finder reaches it before the settings window opens:
///
/// ```swift
/// let install = player.moduleInstaller.map(ModuleInstallModel.init)
/// install?.prepare(fileURL)   // then open the settings window
/// SettingsView(settings: settings, player: player.api, moduleInstall: install)
/// ```
@MainActor
@Observable
public final class ModuleInstallModel {
    /// Where an install is.
    enum Phase: Equatable {
        case idle
        /// Downloading, extracting, or checking the module; how much was downloaded, once the download reports it.
        case preparing(ModuleDownloadProgress?)
        /// Waiting for the user to install or cancel it.
        case confirming(PreparedModule)
    }

    /// What failed and why, for the alert.
    enum Failure: Equatable {
        case install(ModuleInstallError)
        case uninstall(ModuleInstallError)
        case checkForUpdates(ModuleInstallError)

        var error: ModuleInstallError {
            switch self {
            case .install(let error), .uninstall(let error), .checkForUpdates(let error): error
            }
        }
    }

    /// Community Modules, as the page shows it.
    enum Catalog: Equatable {
        case loading
        case loaded([CatalogModule])
        /// Neither the list nor a cached copy could be read.
        case failed(ModuleInstallError)
    }

    @ObservationIgnored let installer: any ModuleInstaller
    private(set) var phase = Phase.idle
    /// Set to `nil` to dismiss.
    var failure: Failure?
    /// From the last check, less the modules installed or uninstalled since; `nil` before the first check.
    private(set) var updates: [ModuleUpdate]?
    private(set) var isCheckingForUpdates = false
    /// `nil` until the page first asks for it.
    private(set) var catalog: Catalog?
    /// Uninstalled while Flow runs: `modules.list` shows them until a restart.
    private(set) var uninstalled: Set<String> = []
    /// The settings window shows the Modules page, then clears it.
    var isModulesPageRequested = false
    /// Installed or uninstalled while the check runs, whose answer is older.
    @ObservationIgnored private var changedDuringCheck: Set<String> = []
    /// Tells this preparation's download progress from that of one it replaced, which may still arrive.
    @ObservationIgnored private var preparationCount = 0
    /// Tests await these.
    @ObservationIgnored private(set) var preparation: Task<Void, Never>?
    @ObservationIgnored private(set) var updateCheck: Task<Void, Never>?
    @ObservationIgnored private(set) var catalogLoad: Task<Void, Never>?

    public init(installer: any ModuleInstaller) {
        self.installer = installer
    }

    /// Shows the Modules page in the settings window, now or once it opens.
    public func showModulesPage() {
        isModulesPageRequested = true
    }

    /// A `.flowmodule` file, which `prepare(_:)` takes rather than playing it.
    public static func isModuleFile(_ url: URL) -> Bool {
        url.isFileURL && url.pathExtension.lowercased() == "flowmodule"
    }

    /// Checks the `.flowmodule` at `url`, a file or GitHub URL, for the user to confirm; replaces an install in progress.
    public func prepare(_ url: URL) {
        prepare { [installer] progress throws(ModuleInstallError) in try await installer.prepare(url, progress: progress) }
    }

    /// Downloads and checks a module of Community Modules for the user to confirm, as `prepare(_:)` a URL.
    func prepare(_ module: CatalogModule) {
        prepare { [installer] progress throws(ModuleInstallError) in try await installer.prepare(module, progress: progress) }
    }

    private func prepare(
        _ operation: @escaping @MainActor (@escaping @MainActor (ModuleDownloadProgress) -> Void) async throws(ModuleInstallError) -> PreparedModule
    ) {
        cancel()
        phase = .preparing(nil)
        preparationCount += 1
        let count = preparationCount
        preparation = Task {
            do throws(ModuleInstallError) {
                let module = try await operation { [self] progress in
                    guard preparationCount == count, case .preparing = phase else { return }
                    phase = .preparing(progress)
                }
                // Cancelled once ready: a file's checks do not stop midway.
                guard !Task.isCancelled else {
                    installer.cancel(module)
                    return
                }
                phase = .confirming(module)
            } catch {
                guard !Task.isCancelled else { return }
                phase = .idle
                if error != .cancelled { failure = .install(error) }
            }
        }
    }

    /// Stops the preparation, or discards the module waiting for confirmation.
    func cancel() {
        preparation?.cancel()
        preparation = nil
        if case .confirming(let module) = phase { installer.cancel(module) }
        phase = .idle
    }

    /// Installs the module waiting for confirmation.
    func install() {
        guard case .confirming(let module) = phase else { return }
        preparation = nil
        phase = .idle
        do throws(ModuleInstallError) {
            try installer.install(module)
            uninstalled.remove(module.id)
            dropUpdate(of: module.id)
        } catch {
            failure = .install(error)
        }
    }

    /// The confirmation sheet shows; dismissing it cancels.
    var isShowingConfirmation: Bool {
        get { phase != .idle }
        set { if !newValue { cancel() } }
    }

    var isShowingFailure: Bool {
        get { failure != nil }
        set { if !newValue { failure = nil } }
    }

    // MARK: Installed modules

    /// Installed, not from `--module`, and not uninstalled already.
    func canUninstall(_ module: PlayerModule) -> Bool {
        module.version != nil && module.source != PlayerModule.developmentSource && !uninstalled.contains(module.id)
    }

    func uninstall(_ id: String) {
        do throws(ModuleInstallError) {
            try installer.uninstall(id)
            uninstalled.insert(id)
            dropUpdate(of: id)
        } catch {
            failure = .uninstall(error)
        }
    }

    /// Loads Community Modules unless it has, or is; again after it failed.
    func loadCatalog() {
        switch catalog {
        case .loading, .loaded: return
        case .failed, nil: break
        }
        catalog = .loading
        catalogLoad = Task {
            do throws(ModuleInstallError) {
                catalog = try await .loaded(installer.catalog())
            } catch {
                catalog = .failed(error)
            }
        }
    }

    /// What the page offers for `module` given the installed `modules`: `nil` to install it.
    func installedVersion(of module: CatalogModule, in modules: [PlayerModule]) -> String? {
        guard !uninstalled.contains(module.id) else { return nil }
        return modules.first { $0.id == module.id }?.version
    }

    /// Asks GitHub for newer releases of the modules installed from there, and Community Modules for those installed
    /// from it.
    func checkForUpdates() {
        guard !isCheckingForUpdates else { return }
        isCheckingForUpdates = true
        changedDuringCheck = []
        updateCheck = Task {
            defer { isCheckingForUpdates = false }
            do throws(ModuleInstallError) {
                updates = try await installer.checkForUpdates().filter { !changedDuringCheck.contains($0.id) }
            } catch {
                failure = .checkForUpdates(error)
            }
        }
    }

    private func dropUpdate(of id: String) {
        updates?.removeAll { $0.id == id }
        if isCheckingForUpdates { changedDuringCheck.insert(id) }
    }

    func update(for id: String) -> ModuleUpdate? {
        updates?.first { $0.id == id }
    }

    /// Prepares the newer release, for the user to confirm like any install.
    func install(_ update: ModuleUpdate) {
        switch update.source {
        case .url(let url): prepare(url)
        case .catalog(let module): prepare(module)
        }
    }

    func dataFolder(of id: String) -> URL? {
        installer.dataFolder(of: id)
    }
}
