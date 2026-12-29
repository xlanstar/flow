public import FlowMedia

/// Typed name of a registered property; metadata lives in its `PropertyDescriptor` (docs/properties.md#design).
public struct PropertyKey<Value: PropertyValueConvertible>: Sendable, Hashable {
    public let name: String

    public init(_ name: String) {
        self.name = name
    }
}

/// Catalog entry of a property: what the player enforces for every caller, typed or by name.
public struct PropertyDescriptor: Sendable {
    public let name: String
    public let type: PropertyType
    /// Only the engine writes read-only properties.
    public let isReadOnly: Bool
    /// Settings and per-file overrides may hold it (docs/properties.md#design); never read-only.
    public let isSavable: Bool
    /// One English sentence for automation, e.g. MCP tool descriptions.
    public let summary: String
    /// Value before anything is set; its dynamic type is the property's value type.
    public let defaultValue: any PropertyValueConvertible
    /// Ascending values the `cycle` command steps through, e.g. speed presets; empty if none.
    public let steps: [PropertyValue]
    /// `cycle` goes from the last step to the first (and back with `down`) instead of stopping, e.g. rotation.
    public let wrapsSteps: Bool
    /// Values `cycle` goes through in order, wrapping around (mpv `choice`): a `PropertyChoice` type's cases, or the
    /// fixed values of a `String` property; then the ids in `choicesProperty`.
    public let choices: [String]
    /// A `[String]` property whose values `cycle` goes through after `choices`, e.g. `render.scalers`.
    public let choicesProperty: PropertyKey<[String]>?
    /// The kind of `playback.tracks` entry whose number the property selects, `nil` for off; `cycle` goes through off
    /// and each such track, wrapping around (mpv `cycle sub`).
    public let selectedTrackKind: PlayerTrack.Kind?
    private let normalizer: @Sendable (any PropertyValueConvertible) -> (any PropertyValueConvertible)?
    private let invalidPartsFinder: @Sendable (any PropertyValueConvertible) -> [String]

    /// - Parameters:
    ///   - savable: Settings and per-file overrides may hold it.
    ///   - steps: Ascending numbers for `cycle`.
    ///   - wrapsSteps: `cycle` wraps around `steps` instead of stopping at the ends.
    ///   - choices: For a `String` property, the fixed values `cycle` goes through; a `PropertyChoice` uses its cases.
    ///   - choicesFrom: For a `String` property, more values `cycle` goes through after `choices`.
    ///   - selecting: For an `Int?` property holding a track number of this kind.
    ///   - normalize: Returns the value to store, or `nil` to reject it.
    ///   - invalidParts: Parts of a value `normalize` replaces rather than rejecting the value, e.g. `[0].bypass` of a
    ///     list; settings list them as issues.
    public init<Value>(
        _ key: PropertyKey<Value>,
        default defaultValue: Value,
        readOnly: Bool = false,
        savable: Bool = false,
        steps: [Value] = [],
        wrapsSteps: Bool = false,
        choices: [String] = [],
        choicesFrom choicesProperty: PropertyKey<[String]>? = nil,
        selecting trackKind: PlayerTrack.Kind? = nil,
        summary: String,
        normalize: @escaping @Sendable (Value) -> Value? = { $0 },
        invalidParts: @escaping @Sendable (Value) -> [String] = { _ in [] }
    ) {
        name = key.name
        type = Value.propertyType
        precondition(!(readOnly && savable), "Read-only property \(key.name) cannot be savable")
        isReadOnly = readOnly
        isSavable = savable
        self.summary = summary
        self.defaultValue = defaultValue
        self.steps = steps.map(\.propertyValue)
        self.wrapsSteps = wrapsSteps
        if case .choice(let cases) = Value.propertyType {
            self.choices = cases
        } else {
            let hasChoices = !choices.isEmpty || choicesProperty != nil
            precondition(!hasChoices || Value.propertyType == .string, "Choices of \(key.name) need a String")
            self.choices = choices
        }
        self.choicesProperty = choicesProperty
        precondition(trackKind == nil || Value.propertyType == .optional(.int), "Track selector \(key.name) must be Int?")
        selectedTrackKind = trackKind
        // Unwrap before casting: casting a nil optional to an optional `Value` would succeed.
        normalizer = { value in
            guard let typed = value as? Value, let normalized = normalize(typed) else { return nil }
            return normalized
        }
        invalidPartsFinder = { value in
            guard let typed = value as? Value else { return [] }
            return invalidParts(typed)
        }
    }

    /// Normalized `value`, or `nil` if invalid or not of the property's value type.
    public func normalize<Value: PropertyValueConvertible>(_ value: Value) -> Value? {
        guard let normalized = normalizer(value) else { return nil }
        return normalized as? Value
    }

    /// `value` decoded to the property's type and normalized, as `set(property:to:)` would store it; `nil` if invalid.
    public func normalize(propertyValue value: PropertyValue) -> PropertyValue? {
        func decode<Value: PropertyValueConvertible>(_: Value) -> PropertyValue? {
            Value(propertyValue: value).flatMap { normalize($0) }.map(\.propertyValue)
        }
        return decode(defaultValue)
    }

    /// Parts of `value` that `normalize(propertyValue:)` replaces because they are invalid, e.g. `[0].bypass`; empty if
    /// none, or if `value` is not of the property's type.
    public func invalidParts(of value: PropertyValue) -> [String] {
        func find<Value: PropertyValueConvertible>(_: Value) -> [String] {
            Value(propertyValue: value).map { invalidPartsFinder($0) } ?? []
        }
        return find(defaultValue)
    }
}

/// Untyped property value, for callers that address properties by name (MCP, settings files).
public enum PropertyValue: Sendable, Equatable {
    /// `nil` of an optional property.
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case time(MediaTime)
    case string(String)
    case error(PlayerError)
    case size(PixelSize)
    case track(PlayerTrack)
    case module(PlayerModule)
    case nodeType(PlayerNodeType)
    case array([PropertyValue])
    case object(PropertyObject)
}

/// Value type of a property, e.g. to build a JSON schema.
public indirect enum PropertyType: Sendable, Equatable {
    case bool
    case int
    case double
    case time
    case string
    /// One of these strings, encoded as `.string` (mpv `choice`; `PropertyChoice`).
    case choice([String])
    case error
    case size
    case track
    case module
    case nodeType
    case optional(PropertyType)
    case array(PropertyType)
    /// Any members, e.g. the arguments of a `render.frame-nodes` entry.
    case object
}

/// A Swift type a property can hold, with its `PropertyValue` encoding.
public protocol PropertyValueConvertible: Sendable, Equatable {
    static var propertyType: PropertyType { get }
    /// `nil` if `propertyValue` does not encode this type.
    init?(propertyValue: PropertyValue)
    var propertyValue: PropertyValue { get }
    /// What typed reads return while no property of the name is registered with this type, e.g. its module is
    /// inactive: `false`, `0`, empty, `nil`, or the first choice.
    static var placeholder: Self { get }
}

/// A property type with a fixed set of values, its cases (mpv `choice`); encoded as the case's raw value.
public protocol PropertyChoice: PropertyValueConvertible, RawRepresentable<String>, CaseIterable {}

extension PropertyChoice {
    public static var propertyType: PropertyType { .choice(allCases.map(\.rawValue)) }

    public init?(propertyValue: PropertyValue) {
        guard case .string(let name) = propertyValue else { return nil }
        self.init(rawValue: name)
    }

    public var propertyValue: PropertyValue { .string(rawValue) }

    public static var placeholder: Self {
        guard let first = allCases.first else { preconditionFailure("\(Self.self) has no cases") }
        return first
    }
}

extension Bool: PropertyValueConvertible {
    public static var propertyType: PropertyType { .bool }

    public init?(propertyValue: PropertyValue) {
        guard case .bool(let value) = propertyValue else { return nil }
        self = value
    }

    public var propertyValue: PropertyValue { .bool(self) }
    public static var placeholder: Bool { false }
}

extension Int: PropertyValueConvertible {
    public static var propertyType: PropertyType { .int }

    /// Also accepts integral doubles: JSON has only one number type.
    public init?(propertyValue: PropertyValue) {
        switch propertyValue {
        case .int(let value): self = value
        case .double(let value):
            guard let value = Int(exactly: value) else { return nil }
            self = value
        default: return nil
        }
    }

    public var propertyValue: PropertyValue { .int(self) }
    public static var placeholder: Int { 0 }
}

extension Double: PropertyValueConvertible {
    public static var propertyType: PropertyType { .double }

    public init?(propertyValue: PropertyValue) {
        switch propertyValue {
        case .double(let value): self = value
        case .int(let value): self = Double(value)
        default: return nil
        }
    }

    public var propertyValue: PropertyValue { .double(self) }
    public static var placeholder: Double { 0 }
}

extension MediaTime: PropertyValueConvertible {
    public static var propertyType: PropertyType { .time }

    /// Also accepts seconds as a number.
    public init?(propertyValue: PropertyValue) {
        switch propertyValue {
        case .time(let value): self = value
        case .int, .double:
            // Nanoseconds must fit in Int64.
            guard let seconds = Double(propertyValue: propertyValue), abs(seconds) < 9e9 else { return nil }
            self.init(seconds: seconds)
        default: return nil
        }
    }

    public var propertyValue: PropertyValue { .time(self) }
    public static var placeholder: MediaTime { .zero }
}

extension String: PropertyValueConvertible {
    public static var propertyType: PropertyType { .string }

    public init?(propertyValue: PropertyValue) {
        guard case .string(let value) = propertyValue else { return nil }
        self = value
    }

    public var propertyValue: PropertyValue { .string(self) }
    public static var placeholder: String { "" }
}

extension PlaybackState: PropertyChoice {}

extension PlayerError: PropertyValueConvertible {
    public static var propertyType: PropertyType { .error }

    public init?(propertyValue: PropertyValue) {
        guard case .error(let value) = propertyValue else { return nil }
        self = value
    }

    public var propertyValue: PropertyValue { .error(self) }
    public static var placeholder: PlayerError { PlayerError(.internal) }
}

extension PixelSize: PropertyValueConvertible {
    public static var propertyType: PropertyType { .size }

    public init?(propertyValue: PropertyValue) {
        guard case .size(let value) = propertyValue else { return nil }
        self = value
    }

    public var propertyValue: PropertyValue { .size(self) }
    public static var placeholder: PixelSize { .zero }
}

extension PlayerTrack: PropertyValueConvertible {
    public static var propertyType: PropertyType { .track }

    public init?(propertyValue: PropertyValue) {
        guard case .track(let value) = propertyValue else { return nil }
        self = value
    }

    public var propertyValue: PropertyValue { .track(self) }
    public static var placeholder: PlayerTrack { PlayerTrack(kind: .video, number: 0, codec: CodecID("")) }
}

extension PlayerModule: PropertyValueConvertible {
    public static var propertyType: PropertyType { .module }

    public init?(propertyValue: PropertyValue) {
        guard case .module(let value) = propertyValue else { return nil }
        self = value
    }

    public var propertyValue: PropertyValue { .module(self) }
    public static var placeholder: PlayerModule { PlayerModule(id: "", name: "", isDisabled: false, isActive: false) }
}

extension Array: PropertyValueConvertible where Element: PropertyValueConvertible {
    public static var propertyType: PropertyType { .array(Element.propertyType) }

    /// `nil` if any element does not decode.
    public init?(propertyValue: PropertyValue) {
        guard case .array(let values) = propertyValue else { return nil }
        var elements: [Element] = []
        elements.reserveCapacity(values.count)
        for value in values {
            guard let element = Element(propertyValue: value) else { return nil }
            elements.append(element)
        }
        self = elements
    }

    public var propertyValue: PropertyValue { .array(map(\.propertyValue)) }
    public static var placeholder: [Element] { [] }
}

extension Optional: PropertyValueConvertible where Wrapped: PropertyValueConvertible {
    public static var propertyType: PropertyType { .optional(Wrapped.propertyType) }

    public init?(propertyValue: PropertyValue) {
        if propertyValue == .null {
            self = .none
        } else if let value = Wrapped(propertyValue: propertyValue) {
            self = .some(value)
        } else {
            return nil
        }
    }

    public var propertyValue: PropertyValue { map(\.propertyValue) ?? .null }
    public static var placeholder: Wrapped? { nil }
}
