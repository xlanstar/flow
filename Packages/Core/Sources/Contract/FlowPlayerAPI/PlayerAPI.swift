public import FlowMedia
public import Foundation

/// The player's public surface for UI, automation, and modules (docs/architecture/player-api.md).
///
/// Reads of `value(of:)` participate in Observation tracking, so SwiftUI views and `@Observable` models update
/// when a property changes.
///
/// ```swift
/// try player.set(.audioVolume, to: 50)
/// let token = player.observe(.playbackPaused) { paused in … }
/// try await player.execute(.seek, SeekRequest(to: MediaTime(seconds: 10), mode: .exact))
/// ```
@MainActor
public protocol PlayerAPI: AnyObject {
    /// Registered properties in registration order: built-in, then the frontend's and modules'. Observable.
    var properties: [PropertyDescriptor] { get }
    /// `Value.placeholder` while no property of the name is registered with this value type, e.g. its module is
    /// inactive; a view reading it updates once it is registered.
    func value<Value>(of key: PropertyKey<Value>) -> Value
    /// Throws for unknown and read-only properties and invalid values; normalized values (e.g. clamped) are stored.
    func set<Value>(_ key: PropertyKey<Value>, to value: Value) throws(PropertyError)
    /// Calls `handler` after each change until the token is cancelled or released. Also before registration and across
    /// revocation: registering changes the value to the default, revoking to `Value.placeholder`.
    func observe<Value>(_ key: PropertyKey<Value>, _ handler: @escaping @MainActor (Value) -> Void) -> ObserverToken
    /// By name; `nil` if not registered.
    func value(ofProperty name: String) -> PropertyValue?
    /// By name, as `observe(_:_:)`: for callers that know only the name, e.g. of a property a module's node reads. The
    /// value is `nil` while the property is not registered.
    func observe(property name: String, _ handler: @escaping @MainActor (PropertyValue?) -> Void) -> ObserverToken
    /// By name; decodes `value` to the property's type, then behaves like `set(_:to:)`.
    func set(property name: String, to value: PropertyValue) throws(PropertyError)
    func execute<Arguments>(_ command: CommandKey<Arguments>, _ arguments: Arguments) async throws
    /// Commands with a text form in registration order: built-in, then the frontend's and modules'. Observable.
    var commands: [CommandDescriptor] { get }
    /// A command line, e.g. a key binding's, parsed by its entry in `commands`; throws `CommandError` if the name or
    /// arguments are invalid.
    func execute(_ command: InputCommand) async throws
    /// Key bindings in input.conf order, the user's input.conf over the defaults; frontends turn them into shortcuts and
    /// menu items. Observable.
    var bindings: [InputBinding] { get }
    /// Calls `handler` for each event until the token is cancelled or released.
    func onEvent(_ handler: @escaping @MainActor (PlayerEvent) -> Void) -> ObserverToken
    /// Counters at this moment, read from the engine on each call; not observable, so poll at the rate you need.
    var statistics: PlayerStatistics { get }
    /// The keyframe at or before `time`, in SDR and at most `maxSize` pixels, from a decoder of its own
    /// (docs/architecture/engine.md#縮圖). `nil` without video, with `window.thumbnails` off, or if it fails.
    /// Throws `CancellationError` when the task is cancelled or a newer request replaces this one before it starts.
    func thumbnail(at time: MediaTime, maxSize: PixelSize) async throws -> VideoThumbnail?
}

/// A seek bar thumbnail.
// @unchecked Sendable: `contents` is an immutable IOSurface, which is thread-safe.
public struct VideoThumbnail: @unchecked Sendable, Equatable {
    /// Presentation time of the keyframe shown.
    public let time: MediaTime
    public let size: PixelSize
    /// For `CALayer.contents`: an IOSurface tagged with its color space, so the image is never copied. Opaque, so the
    /// contract needs no IOSurface.
    public let contents: AnyObject

    public init(time: MediaTime, size: PixelSize, contents: AnyObject) {
        self.time = time
        self.size = size
        self.contents = contents
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.time == rhs.time && lhs.size == rhs.size && lhs.contents === rhs.contents
    }
}

extension PlayerAPI {
    public func execute(_ command: CommandKey<Void>) async throws {
        try await execute(command, ())
    }

    /// One command line as input.conf writes it; key bindings, `flow -c`, and MCP `command` all run here.
    /// Report failures with `failureMessage(for:)`.
    public func execute(line: String) async throws {
        guard let words = InputCommand.words(in: Substring(line)) else {
            throw CommandError.invalidArguments(line.trimmingCharacters(in: .whitespaces))
        }
        guard let command = InputCommand(words: words[...]) else { throw CommandError.empty }
        try await execute(command)
    }
}

/// One English line for an error from `PlayerAPI`, the same in `flow`, MCP, and logs: stable, not localized.
public func failureMessage(for error: any Error) -> String {
    switch error {
    case CommandError.empty: "empty command"
    case CommandError.unknownCommand(let name): "unknown command: \(name)"
    case CommandError.invalidArguments(let line): "invalid arguments: \(line)"
    case PropertyError.unknown(let name): "unknown property: \(name)"
    case PropertyError.readOnly(let name): "read-only property: \(name)"
    case PropertyError.invalidValue(let name): "invalid value for \(name)"
    case PropertyError.notSavable(let name): "not savable: \(name)"
    case PropertyError.notText(let name): "not settable as text: \(name)"
    // The stable code for matching, the user's sentence, and the detail to fix the call.
    case let error as PlayerError: "\(error.code.rawValue): \(error.englishMessage)" + (error.detail.isEmpty ? "" : " (\(error.detail))")
    case is CancellationError: "cancelled"
    default: String(describing: error)
    }
}

/// Typed, named command.
public struct CommandKey<Arguments: Sendable>: Sendable, Hashable {
    public let name: String

    public init(_ name: String) {
        self.name = name
    }
}

public enum PropertyError: Error, Sendable, Equatable {
    /// No property registered with the name.
    case unknown(String)
    case readOnly(String)
    case invalidValue(String)
    /// Settings and per-file overrides hold only savable properties.
    case notSavable(String)
    /// A list or object, which the `set` command cannot write as text.
    case notText(String)

    /// The property's name.
    public var name: String {
        switch self {
        case .unknown(let name), .readOnly(let name), .invalidValue(let name), .notSavable(let name), .notText(let name): name
        }
    }
}

public enum CommandError: Error, Sendable, Equatable {
    /// The command line has no words.
    case empty
    /// No handler registered for the command name.
    case unknownCommand(String)
    /// The command line's arguments do not parse, or its quotes do not (`InputCommand.words(in:)`).
    case invalidArguments(String)
}

/// Player notifications. Properties are updated before the event that reports their change is delivered
/// (docs/architecture/player-api.md#commandproperty-系統).
public enum PlayerEvent: Sendable, Equatable {
    /// Media opened and components chosen.
    case fileLoaded(URL)
    /// A seek started.
    case seek(MediaTime)
    /// Playback resumed after load or seek: the first frame of the new position is shown.
    case playbackRestart
    /// A track change took effect (`sub.track`); not sent for the tracks a load picks.
    case trackSwitched
    case endFile(EndFileReason)
}

public enum EndFileReason: Sendable, Equatable {
    case endOfFile
    case stopped
    case error(PlayerError)
}

/// Keeps an observation alive; cancels it when cancelled or released.
@MainActor
public final class ObserverToken {
    private var onCancel: (@MainActor () -> Void)?

    public init(_ onCancel: @escaping @MainActor () -> Void) {
        self.onCancel = onCancel
    }

    public func cancel() {
        let action = onCancel
        onCancel = nil
        action?()
    }

    isolated deinit {
        cancel()
    }
}
