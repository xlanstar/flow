public import FlowPlayerAPI

/// A first-party module: registers implementations and its vocabulary, nothing else at load time
/// (docs/architecture/modules.md#module-api).
public protocol FlowModule: AnyObject, SendableMetatype {
    /// Stable identifier, e.g. `dev.lanstar.flow.ffmpeg`: `modules.disabled` keeps it, so it never changes. The
    /// `dev.lanstar.flow.` prefix is reserved for first-party modules.
    static var id: String { get }
    /// Display name, e.g. `FFmpeg`.
    static var name: String { get }
    init()
    /// Register everything here. `FlowModuleHost` revokes all registrations on deactivation; registering afterwards
    /// throws `.revoked`.
    @MainActor func activate(_ context: ModuleContext) throws
    /// Release module-level state; registrations are revoked by the host.
    @MainActor func deactivate()
}

/// What a module can extend, tagged with the module: its registrations are revoked when it is deactivated.
@MainActor
public struct ModuleContext {
    /// The module's components.
    public let components: any ComponentRegistry
    /// The module's properties, commands, and default key bindings (docs/architecture/player-api.md#commands-and-properties).
    public let vocabulary: any VocabularyRegistry
    /// Command / Property / Event (docs/architecture/player-api.md).
    public let player: any PlayerAPI
    private let registries: [Any]

    /// - Parameter registries: What `registry(_:)` finds.
    public init(
        components: any ComponentRegistry,
        vocabulary: any VocabularyRegistry,
        player: any PlayerAPI,
        registries: [Any] = []
    ) {
        self.components = components
        self.vocabulary = vocabulary
        self.player = player
        self.registries = registries
    }

    /// The host's registry of type `Registry`, for one the host may not provide: `storage`, or one this target cannot
    /// name (a UI registry), whose target adds an accessor. Throws `.unavailable` if the host provides none.
    public func registry<Registry>(_ type: Registry.Type) throws(RegistrationError) -> Registry {
        for registry in registries {
            if let registry = registry as? Registry { return registry }
        }
        throw .unavailable(String(describing: type))
    }
}
