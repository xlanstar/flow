public import FlowPlayerAPI

/// A module from outside the app, e.g. one loaded at run time, as its source describes it; the composition root adds it
/// after the built-in modules (docs/architecture/modules.md#external-modules). Only contract types, so a module source does not
/// depend on the kernel.
public struct ExternalModule: Sendable {
    /// Stable id; never with the first-party prefix `dev.lanstar.flow.`.
    public var id: String
    public var name: String
    /// SemVer, as `PlayerModule.version`.
    public var version: String?
    /// Where it came from, as `PlayerModule.source`.
    public var source: String?
    public var placement: ModulePlacement
    /// Cannot throw: load beforehand and let `activate` throw.
    public var make: @MainActor @Sendable () -> any FlowModule
    /// Runs once the module is retired (uninstalled or upgraded) and inactive, e.g. to release what loading it made; never
    /// at shutdown.
    public var retire: (@MainActor @Sendable () -> Void)?

    public init(
        id: String,
        name: String,
        version: String? = nil,
        source: String? = nil,
        placement: ModulePlacement = .last,
        make: @escaping @MainActor @Sendable () -> any FlowModule,
        retire: (@MainActor @Sendable () -> Void)? = nil
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.source = source
        self.placement = placement
        self.make = make
        self.retire = retire
    }
}
