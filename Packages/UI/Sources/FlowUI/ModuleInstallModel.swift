import FlowPlayerAPI
public import FlowSettingsAPI
public import Foundation
import Observation

/// The Modules page's installs, updates, and uninstalls through `ModuleInstaller` (docs/architecture/modules.md#安裝):
/// `prepare(_:)` checks a module, which installs once the user confirms. The app makes it, so a `.flowmodule` opened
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

    @ObservationIgnored let installer: any ModuleInstaller
    private(set) var phase = Phase.idle
    /// Set to `nil` to dismiss.
    var failure: Failure?
    /// From the last check, less the modules installed or uninstalled since; `nil` before the first check.
    private(set) var updates: [ModuleUpdate]?
    private(set) var isCheckingForUpdates = false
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
        cancel()
        phase = .preparing(nil)
        preparationCount += 1
        let count = preparationCount
        preparation = Task {
            do throws(ModuleInstallError) {
                let module = try await installer.prepare(url) { [self] progress in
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

    /// Asks GitHub for newer releases of the modules installed from there.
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
        prepare(update.url)
    }

    func dataFolder(of id: String) -> URL? {
        installer.dataFolder(of: id)
    }
}
