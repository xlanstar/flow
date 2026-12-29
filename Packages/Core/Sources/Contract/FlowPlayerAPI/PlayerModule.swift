/// A module in `modules.list` (docs/architecture/modules.md#enabling-and-disabling).
// Encodable only, for MCP, like `PlayerTrack`.
public struct PlayerModule: Sendable, Equatable, Encodable {
    /// Stable id, as `modules.disabled` holds it.
    public var id: String
    /// Display name.
    public var name: String
    /// SemVer of a third-party module; `nil` for one built in.
    public var version: String?
    /// Where a third-party module came from: `file`, `github:<owner>/<repo>`, or `development` (`--module`); `nil` for
    /// one built in.
    public var source: String?
    /// Where a third-party module goes in the preference order; `nil` for one built in.
    public var placement: ModulePlacement?
    /// In `modules.disabled`.
    public var isDisabled: Bool
    /// Its components are registered: enabled, or disabled or retired but the only provider of a required kind.
    public var isActive: Bool
    /// Uninstalled or upgraded while running: off once `onlyProviderOf` is empty, gone or replaced at the next launch.
    public var needsRestart: Bool
    /// Why it failed to start; `nil` once it starts.
    public var failure: String?
    /// Required component kinds no other module provides, e.g. `display runtime`: while not empty it stays active,
    /// whatever `modules.disabled` says.
    public var onlyProviderOf: [String]

    /// `source` of a module installed from a file.
    public static let fileSource = "file"
    /// `source` of a module `--module` gives.
    public static let developmentSource = "development"
    /// `source` of a module installed from GitHub, before `<owner>/<repo>`.
    public static let gitHubSourcePrefix = "github:"
    /// `source` of a module installed from Community Modules, which updates it.
    public static let catalogSource = "catalog"

    public init(
        id: String,
        name: String,
        version: String? = nil,
        source: String? = nil,
        placement: ModulePlacement? = nil,
        isDisabled: Bool,
        isActive: Bool,
        needsRestart: Bool = false,
        failure: String? = nil,
        onlyProviderOf: [String] = []
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.source = source
        self.placement = placement
        self.isDisabled = isDisabled
        self.isActive = isActive
        self.needsRestart = needsRestart
        self.failure = failure
        self.onlyProviderOf = onlyProviderOf
    }
}
