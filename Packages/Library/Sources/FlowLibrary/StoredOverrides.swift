import CoreFoundation
import FlowPlayerAPI
import Foundation

/// Per-file overrides in the store: a binary property list, which keeps booleans, integers, and reals apart. Not
/// `Codable`: its synthesized coding for `PropertyValue`'s cases cost about 20 KB of binary.
enum StoredOverrides {
    /// Leaves out values no remembered property has (`nil`, times, errors, tracks, objects); empty for no overrides.
    static func encode(_ overrides: [String: PropertyValue]) throws -> Data {
        let plist = overrides.compactMapValues(object)
        guard !plist.isEmpty else { return Data() }
        return try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
    }

    /// Empty for data that is no such property list.
    static func decode(_ data: Data) -> [String: PropertyValue] {
        guard !data.isEmpty,
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return [:] }
        return plist.compactMapValues(value)
    }

    private static func object(_ value: PropertyValue) -> Any? {
        switch value {
        case .bool(let value): return value
        case .int(let value): return value
        case .double(let value): return value
        case .string(let value): return value
        case .array(let values):
            let objects = values.compactMap(object)
            return objects.count == values.count ? objects : nil
        case .null, .time, .error, .size, .track, .module, .nodeType, .object: return nil
        }
    }

    private static func value(_ object: Any) -> PropertyValue? {
        switch object {
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
            return CFNumberIsFloatType(number) ? .double(number.doubleValue) : .int(number.intValue)
        case let string as String:
            return .string(string)
        case let array as [Any]:
            let values = array.compactMap(value)
            return values.count == array.count ? .array(values) : nil
        default:
            return nil
        }
    }
}
