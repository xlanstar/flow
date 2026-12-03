/// A module from outside the app, e.g. one loaded at run time, as its source describes it; the composition root adds it
/// after the built-in modules (docs/architecture/modules.md#外部模組). Only contract types, so a module source does not
/// depend on the kernel.
public struct ExternalModule: Sendable {
    /// Where it goes in the preference order, relative to module ids.
    public enum Placement: Sendable, Equatable {
        case first
        case last
        case before(String)
        case after(String)
    }

    /// Stable id; never with the first-party prefix `dev.lanstar.flow.`.
    public var id: String
    public var name: String
    public var placement: Placement
    /// Cannot throw: load beforehand and let `activate` throw.
    public var make: @MainActor @Sendable () -> any FlowModule
    /// Runs once the module is retired (uninstalled or upgraded) and inactive, e.g. to release what loading it made; never
    /// at shutdown.
    public var retire: (@MainActor @Sendable () -> Void)?

    public init(
        id: String,
        name: String,
        placement: Placement = .last,
        make: @escaping @MainActor @Sendable () -> any FlowModule,
        retire: (@MainActor @Sendable () -> Void)? = nil
    ) {
        self.id = id
        self.name = name
        self.placement = placement
        self.make = make
        self.retire = retire
    }
}
