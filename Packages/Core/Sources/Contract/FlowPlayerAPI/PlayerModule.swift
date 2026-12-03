/// A module in `modules.list` (docs/architecture/modules.md#啟用與停用).
// Encodable only, for MCP, like `PlayerTrack`.
public struct PlayerModule: Sendable, Equatable, Encodable {
    /// Stable id, as `modules.disabled` holds it.
    public var id: String
    /// Display name.
    public var name: String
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

    public init(
        id: String,
        name: String,
        isDisabled: Bool,
        isActive: Bool,
        needsRestart: Bool = false,
        failure: String? = nil,
        onlyProviderOf: [String] = []
    ) {
        self.id = id
        self.name = name
        self.isDisabled = isDisabled
        self.isActive = isActive
        self.needsRestart = needsRestart
        self.failure = failure
        self.onlyProviderOf = onlyProviderOf
    }
}
