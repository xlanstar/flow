import FlowMedia
import Foundation

extension PropertyValue {
    /// The value as a `JSONSerialization` object, as MCP shows it (docs/mcp.md#playback-state): times in seconds to the
    /// millisecond, sizes as `{width, height}`, errors, tracks, modules, and node types as objects.
    public var jsonObject: Any {
        switch self {
        case .null: NSNull()
        case .bool(let value): value
        case .int(let value): value
        case .double(let value): value
        case .time(let time): (time.seconds * 1000).rounded() / 1000
        case .string(let value): value
        case .error(let error): ["code": error.code.rawValue, "message": error.englishMessage, "detail": error.detail]
        case .size(let size): ["width": size.width, "height": size.height]
        case .track(let track): Self.jsonObject(encoding: track)
        case .module(let module): Self.jsonObject(encoding: module)
        case .nodeType(let type): type.jsonObject
        case .array(let values): values.map(\.jsonObject)
        case .object(let object): Dictionary(uniqueKeysWithValues: object.members.map { ($0.key, $0.value.jsonObject) })
        }
    }

    /// From a `JSONSerialization` object. Numbers become `.double`: the player decodes them to the property's type, so
    /// JSON's single number type is enough. Object keys come sorted: JSON objects have no order.
    public init(jsonObject: Any) {
        switch jsonObject {
        case let value as String: self = .string(value)
        // `JSONSerialization` reads long decimals as `NSDecimalNumber`, whose `doubleValue` may round.
        case let value as NSDecimalNumber: self = .double(Double(value.stringValue) ?? value.doubleValue)
        case let value as NSNumber: self = CFGetTypeID(value) == CFBooleanGetTypeID() ? .bool(value.boolValue) : .double(value.doubleValue)
        case let value as [Any]: self = .array(value.map(PropertyValue.init(jsonObject:)))
        case let value as [String: Any]:
            self = .object(PropertyObject(value.sorted { $0.key < $1.key }.map { ($0.key, PropertyValue(jsonObject: $0.value)) }))
        default: self = .null
        }
    }

    /// Through the type's own `Encodable` conformance, which the binary has anyway.
    private static func jsonObject(encoding value: some Encodable) -> Any {
        (try? JSONEncoder().encode(value)).flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? NSNull()
    }
}

extension PlayerNodeType {
    /// Titles in English, as `PlayerError.englishMessage`.
    var jsonObject: Any {
        [
            "id": id, "title": english(title), "runtime": runtime, "module": module ?? NSNull(), "graph": graph.rawValue, "addable": isAddable,
            "parameters": parameters.map { $0.jsonObject(files: files[$0.name]) },
        ] as [String: Any]
    }
}

extension NodeParameter {
    /// `kind`: `number` or `integer` (with `minimum` and `maximum`), `boolean`, `choice` (with `choices`), or `file` (the
    /// name of an imported file, with `extensions` and `files`, the names imported).
    func jsonObject(files: [String]?) -> Any {
        var object: [String: Any] = ["name": name, "title": english(title), "default": defaultValue.jsonObject]
        switch kind {
        case .number(let range, let isInteger):
            object["kind"] = isInteger ? "integer" : "number"
            object["minimum"] = range.lowerBound
            object["maximum"] = range.upperBound
        case .bool:
            object["kind"] = "boolean"
        case .choice(let choices):
            object["kind"] = "choice"
            object["choices"] = choices
        case .file(let extensions):
            object["kind"] = "file"
            object["extensions"] = extensions
            object["files"] = files ?? []
        }
        return object
    }
}

private func english(_ resource: LocalizedStringResource) -> String {
    var resource = resource
    resource.locale = Locale(identifier: "en")
    return String(localized: resource)
}
