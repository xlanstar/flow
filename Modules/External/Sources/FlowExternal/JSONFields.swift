import Foundation

/// Typed reads of a JSON object's keys from the module, e.g. a node's descriptor: a missing key is `nil`, one of another
/// type an error naming `what`.
struct JSONFields {
    let object: [String: Any]
    /// Starts each error, e.g. `descriptor`.
    let what: String

    init(_ json: String, _ what: String) throws(NativeModuleError) {
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            throw .invalid("\(what): not a JSON object")
        }
        self.init(object: object, what)
    }

    init(object: [String: Any], _ what: String) {
        self.object = object
        self.what = what
    }

    func error(_ message: String) -> NativeModuleError {
        .invalid("\(what): \(message)")
    }

    func string(_ key: String) throws(NativeModuleError) -> String? {
        try value(key, "a string") { $0 as? String }
    }

    func strings(_ key: String) throws(NativeModuleError) -> [String]? {
        try value(key, "an array of strings") { $0 as? [String] }
    }

    func bool(_ key: String) throws(NativeModuleError) -> Bool? {
        try value(key, "a boolean") { value in
            guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
            return number.boolValue
        }
    }

    func int(_ key: String) throws(NativeModuleError) -> Int? {
        try value(key, "an integer") { value in
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            // Not through Double, which cannot hold Int.max; the comparison refuses an unsigned one above it.
            guard !CFNumberIsFloatType(number) else { return Int(exactly: number.doubleValue) }
            return number == NSNumber(value: number.int64Value) ? number.intValue : nil
        }
    }

    func double(_ key: String) throws(NativeModuleError) -> Double? {
        try value(key, "a number") { value in
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            return number.doubleValue
        }
    }

    private func value<Value>(_ key: String, _ type: String, _ cast: (Any) -> Value?) throws(NativeModuleError) -> Value? {
        guard let value = object[key] else { return nil }
        guard let cast = cast(value) else { throw error("\(key) is not \(type)") }
        return cast
    }
}
