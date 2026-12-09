public import Foundation

/// Installs, updates, and uninstalls third-party modules (docs/architecture/modules.md#安裝): `prepare` checks a module
/// for the user to confirm, then `install` or `cancel` it.
@MainActor
public protocol ModuleInstaller: AnyObject {
    /// Extracts and checks the `.flowmodule` at `url`, which `install(_:)` or `cancel(_:)` then takes: a file URL, or
    /// `https://github.com/<owner>/<repo>` (the latest release), its `/releases/tag/<tag>`, or
    /// `/releases/download/<tag>/<file>.flowmodule`, downloaded until the task is cancelled.
    func prepare(_ url: URL) async throws(ModuleInstallError) -> PreparedModule
    /// Installs `module`, from `prepare(_:)`: it starts now, or at the next launch when it replaces a module added
    /// already (`PlayerModule.needsRestart`) or Flow runs in safe mode.
    func install(_ module: PreparedModule) throws(ModuleInstallError)
    /// Discards `module`, from `prepare(_:)`.
    func cancel(_ module: PreparedModule)
    /// Removes the installed version of the module `id`: off now, gone at the next launch. Its data and where it came
    /// from stay.
    func uninstall(_ id: String) throws(ModuleInstallError)
    /// The modules installed from GitHub whose latest release is newer.
    func checkForUpdates() async throws(ModuleInstallError) -> [ModuleUpdate]
}

/// A checked module waiting for the user to confirm it, with what the confirmation shows.
public struct PreparedModule: Sendable, Equatable {
    /// Where the module goes in the preference order, relative to module ids.
    public enum Placement: Sendable, Equatable {
        case first
        case last
        case before(String)
        case after(String)
    }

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
    public let placement: Placement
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
        placement: Placement = .last,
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

/// An installed module whose GitHub repository has a newer release, which `prepare(url)` then installs.
public struct ModuleUpdate: Sendable, Equatable {
    public let id: String
    /// Installed now.
    public let version: String
    /// The latest release's.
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
    /// `prepare(_:)`: neither a file nor a GitHub URL it takes.
    case unsupportedURL
    /// The GitHub release has no asset whose name ends in `.flowmodule`.
    case noModuleAsset
    /// The GitHub release has more than one, named.
    case multipleModuleAssets([String])
    /// GitHub answered with an HTTP error, e.g. 404 for a repository, release, or asset not found, or 403 when rate
    /// limited.
    case httpStatus(Int)
    /// Reaching GitHub failed, e.g. offline, or its answer did not read.
    case network(String)
    /// The task was cancelled.
    case cancelled
}
