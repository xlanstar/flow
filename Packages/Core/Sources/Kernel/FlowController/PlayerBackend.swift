public import FlowMedia
public import FlowPlayerAPI

/// The engine's side of the player: what `PlayerSession` needs beyond `PlayerAPI`. `PlayerController` implements it.
@MainActor
public protocol PlayerBackend: PlayerAPI {
    /// Stores a value, including read-only properties; normalizes but never throws. Does nothing for a property not
    /// registered with this value type.
    func publish<Value>(_ key: PropertyKey<Value>, _ value: Value)
    /// Installs the handler for `command`, replacing any previous one.
    func register<Arguments>(_ command: CommandKey<Arguments>, handler: @escaping @MainActor (Arguments) async throws -> Void)
    func unregister(_ command: CommandKey<some Any>)
    /// Delivers `event` to every handler.
    func emit(_ event: PlayerEvent)
    /// Installs what `statistics` returns.
    func provideStatistics(_ provider: @escaping @MainActor () -> PlayerStatistics)
    /// Installs what `thumbnail(at:maxSize:)` calls.
    func provideThumbnails(_ provider: @escaping @MainActor (MediaTime, PixelSize) async throws -> VideoThumbnail?)
}

/// What the user's settings files apply to: the user layer and the user's bindings, nothing else
/// (docs/architecture/player-api.md#settings). `PlayerController` implements it.
@MainActor
public protocol SettingsSink: AnyObject {
    /// Every registered property; the savable ones are what settings can hold.
    var properties: [PropertyDescriptor] { get }
    /// Replaces the user layer, also for savable properties registered later; returns what it rejected
    /// (`PlayerController.replaceUserSettings(_:)`).
    @discardableResult
    func replaceUserSettings(_ values: [String: PropertyValue]) -> [PropertyError]
    /// What the user's bindings go over: the built-in defaults, then each owner's.
    var defaultBindings: [InputBinding] { get }
    /// Replaces the user's bindings over the defaults; returns the 1-based numbers of lines that do not parse.
    @discardableResult
    func replaceUserBindings(_ text: String) -> [Int]
}
