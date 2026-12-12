public import FlowPlayerAPI
public import Foundation

/// Installs, updates, and uninstalls third-party modules (docs/architecture/modules.md#安裝): `prepare` checks a module
/// for the user to confirm, then `install` or `cancel` it.
@MainActor
public protocol ModuleInstaller: AnyObject {
    /// Extracts and checks the `.flowmodule` at `url`, which `install(_:)` or `cancel(_:)` then takes: a file URL, or
    /// `https://github.com/<owner>/<repo>`, its `/releases/tag/<tag>`, `/tree/<ref>/<path>`, or
    /// `/releases/download/<tag>/<file>.flowmodule`, downloaded until the task is cancelled. `progress` gets the download's
    /// progress at most every 100 ms and once complete, and nothing for a file.
    func prepare(
        _ url: URL, progress: @escaping @MainActor (ModuleDownloadProgress) -> Void
    ) async throws(ModuleInstallError) -> PreparedModule
    /// Installs `module`, from `prepare(_:progress:)`: it starts now, or at the next launch when it replaces a module added
    /// already (`PlayerModule.needsRestart`) or Flow runs in safe mode.
    func install(_ module: PreparedModule) throws(ModuleInstallError)
    /// Discards `module`, from `prepare(_:progress:)`.
    func cancel(_ module: PreparedModule)
    /// Removes the installed version of the module `id`: off now, gone at the next launch. Its data and where it came
    /// from stay.
    func uninstall(_ id: String) throws(ModuleInstallError)
    /// The modules installed from GitHub whose newest `<id>-<version>.flowmodule` there is newer.
    func checkForUpdates() async throws(ModuleInstallError) -> [ModuleUpdate]
    /// The module `id`'s data folder, `ModuleContext.storage`, to show in Finder; `nil` while it has none.
    func dataFolder(of id: String) -> URL?
}

/// A checked module waiting for the user to confirm it, with what the confirmation shows.
public struct PreparedModule: Sendable, Equatable {
    /// What installing it does to the version installed now.
    public enum Change: Sendable, Equatable {
        case install
        case upgrade(from: String)
        case downgrade(from: String)
        /// The same version again.
        case reinstall
    }

    /// Tells this preparation from others of the same file.
    public let preparation: UUID
    /// The module's id, as `modules.list` shows it.
    public let id: String
    public let name: String
    /// SemVer.
    public let version: String
    /// Where it came from, as `PlayerModule.source`: `file` or `github:<owner>/<repo>`.
    public let source: String
    /// Capabilities it needs from Flow.
    public let requires: [String]
    /// What it registers: FFmpeg codec names, URL schemes, and runtime ids.
    public let codecs: [String]
    public let schemes: [String]
    public let runtimes: [String]
    public let placement: ModulePlacement
    public let change: Change
    /// The module's data folder holds what a module from another source left, which this one will read.
    public let hasOtherSourceData: Bool
    /// The version installed now came from another source, which the user confirms replacing.
    public let replacesOtherSource: Bool

    public init(
        preparation: UUID,
        id: String,
        name: String,
        version: String,
        source: String,
        requires: [String] = [],
        codecs: [String] = [],
        schemes: [String] = [],
        runtimes: [String] = [],
        placement: ModulePlacement = .last,
        change: Change = .install,
        hasOtherSourceData: Bool = false,
        replacesOtherSource: Bool = false
    ) {
        self.preparation = preparation
        self.id = id
        self.name = name
        self.version = version
        self.source = source
        self.requires = requires
        self.codecs = codecs
        self.schemes = schemes
        self.runtimes = runtimes
        self.placement = placement
        self.change = change
        self.hasOtherSourceData = hasOtherSourceData
        self.replacesOtherSource = replacesOtherSource
    }
}

/// The bytes of a module `ModuleInstaller.prepare(_:progress:)` downloaded so far.
public struct ModuleDownloadProgress: Sendable, Equatable {
    public let received: Int64
    /// `nil` while unknown, e.g. without a `Content-Length`.
    public let total: Int64?

    public init(received: Int64, total: Int64?) {
        self.received = received
        self.total = total
    }
}

/// An installed module whose GitHub repository has a newer release, which `prepare(_:progress:)` then installs.
public struct ModuleUpdate: Sendable, Equatable {
    public let id: String
    /// Installed now.
    public let version: String
    /// The newest `<id>-<version>.flowmodule` on GitHub.
    public let newVersion: String
    /// The release's `.flowmodule` asset.
    public let url: URL

    public init(id: String, version: String, newVersion: String, url: URL) {
        self.id = id
        self.version = version
        self.newVersion = newVersion
        self.url = url
    }
}

/// Why `ModuleInstaller` did not install or uninstall a module; details in English.
public enum ModuleInstallError: Error, Sendable, Equatable {
    /// Not a module Flow loads, e.g. built for another ABI.
    case invalidModule(String)
    /// `install(_:)` or `cancel(_:)` took it already.
    case notPrepared
    /// `uninstall(_:)`: no version of the id is installed.
    case notInstalled(String)
    /// Reading or writing its files failed.
    case failed(String)
    /// `prepare(_:progress:)`: neither a file nor a GitHub URL it takes.
    case unsupportedURL
    /// GitHub has no `.flowmodule` asset to install: named `<id>-<version>.flowmodule`, or a release's only one.
    case noModuleAsset
    /// The GitHub repository or release has more than one module, by id.
    case multipleModules([String])
    /// GitHub answered with an HTTP error, e.g. 404 for a repository, release, or asset not found, or 403 when rate
    /// limited.
    case httpStatus(Int)
    /// Reaching GitHub failed, e.g. offline, or its answer did not read.
    case network(String)
    /// The task was cancelled.
    case cancelled

    /// For users, in the app's language; details stay in English.
    public var message: LocalizedStringResource {
        switch self {
        case .invalidModule(let reason): .flowSettingsAPI("This isn’t a module this version of Flow can use: \(reason)")
        case .notPrepared: .flowSettingsAPI("The module was already installed or canceled.")
        case .notInstalled(let id): .flowSettingsAPI("“\(id)” isn’t installed.")
        case .failed(let reason): .flowSettingsAPI("The module’s files can’t be read or written: \(reason)")
        case .unsupportedURL:
            .flowSettingsAPI("Use a .flowmodule file, or the GitHub URL of a repository, a release, a module’s folder, or a .flowmodule download.")
        case .noModuleAsset: .flowSettingsAPI("GitHub has no .flowmodule file named <id>-<version>.flowmodule.")
        case .multipleModules(let ids):
            .flowSettingsAPI(
                "This repository or release has more than one module: \(ids.joined(separator: ", ")). Use the URL of a module’s folder or .flowmodule file."
            )
        case .httpStatus(let status): .flowSettingsAPI("GitHub returned HTTP \(status).")
        case .network(let reason): .flowSettingsAPI("GitHub can’t be reached: \(reason)")
        case .cancelled: .flowSettingsAPI("Canceled.")
        }
    }
}
