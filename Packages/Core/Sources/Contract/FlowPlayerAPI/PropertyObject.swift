/// The members of a JSON object in order, for `PropertyValue.object`; each key once.
///
/// ```swift
/// var node: PropertyObject = ["type": .string("vapoursynth.script"), "bypass": .bool(false)]
/// node["bypass"] = .bool(true)   // keeps its place; a new key goes last, `nil` removes one
/// ```
public struct PropertyObject: Sendable, Equatable, ExpressibleByDictionaryLiteral {
    /// In order.
    public private(set) var keys: [String] = []
    private var values: [String: PropertyValue] = [:]

    public init() {}

    /// A repeated key keeps its first place and its last value, as JSON reads it.
    public init(_ members: some Sequence<(String, PropertyValue)>) {
        for (key, value) in members {
            self[key] = value
        }
    }

    public init(dictionaryLiteral elements: (String, PropertyValue)...) {
        self.init(elements)
    }

    /// Setting a new key appends it; `nil` removes it.
    public subscript(key: String) -> PropertyValue? {
        get { values[key] }
        set {
            if let newValue {
                if values.updateValue(newValue, forKey: key) == nil { keys.append(key) }
            } else if values.removeValue(forKey: key) != nil {
                keys.removeAll { $0 == key }
            }
        }
    }

    /// In order.
    public var members: [(key: String, value: PropertyValue)] {
        keys.compactMap { key in values[key].map { (key, $0) } }
    }
}

extension PropertyObject: PropertyValueConvertible {
    public static var propertyType: PropertyType { .object }

    public init?(propertyValue: PropertyValue) {
        guard case .object(let value) = propertyValue else { return nil }
        self = value
    }

    public var propertyValue: PropertyValue { .object(self) }
    public static var placeholder: PropertyObject { PropertyObject() }
}
