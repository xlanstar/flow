public import Foundation

/// Installs and uninstalls third-party modules (docs/architecture/modules.md#安裝): `prepare` checks a module for the
/// user to confirm, then `install` or `cancel` it.
@MainActor
public protocol ModuleInstaller: AnyObject {
    /// Extracts and checks the `.flowmodule` at `file`, which `install(_:)` or `cancel(_:)` then takes.
    func prepare(_ file: URL) async throws(ModuleInstallError) -> PreparedModule
    /// Installs `module`, from `prepare(_:)`: it starts now, or at the next launch when it replaces a module added
    /// already (`PlayerModule.needsRestart`) or Flow runs in safe mode.
    func install(_ module: PreparedModule) throws(ModuleInstallError)
    /// Discards `module`, from `prepare(_:)`.
    func cancel(_ module: PreparedModule)
    /// Removes the installed version of the module `id`: off now, gone at the next launch. Its data and where it came
    /// from stay.
    func uninstall(_ id: String) throws(ModuleInstallError)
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
    /// Where it came from, as `PlayerModule.source`: `file`.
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
        hasOtherSourceData: Bool = false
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
}
