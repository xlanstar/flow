import Foundation

// The JSON of FlowDisplayNode's descriptor and context (flow_module.h): keys are the Swift names, sizes
// `{width, height}`. The bridge writes descriptors and reads contexts; FlowModuleSDKTesting does the reverse, as Flow.
// PropertyJSON.swift shares the helpers at the end.

extension NodeDescriptor {
    /// FlowDisplayNode.descriptor of a node, or of a sampler if `isSampler`; `id` is FlowComponentInfo's.
    package func abiJSON(isSampler: Bool = false) -> String {
        var object: [String: Any] = [
            "hook": hook.abiName ?? "",
            "isPointwise": isPointwise,
            "isSampler": isSampler,
            "readsInput": readsInput,
            "qualityLevels": qualityLevels,
            "properties": properties,
            "bindings": bindings,
        ]
        object["colorSpace"] = colorSpace?.rawValue
        object["savedTexture"] = savedTexture
        return jsonText(object)
    }

    /// The descriptor JSON's "isSampler", which is not a field: the node's protocol says it.
    package static func isSampler(json: String) throws(ModuleError) -> Bool {
        try JSONFields(json, "descriptor").bool("isSampler") ?? false
    }

    /// Reads it as Flow does: only `hook` is required, unknown keys are ignored.
    package init(id: String, json: String) throws(ModuleError) {
        let fields = try JSONFields(json, "descriptor")
        guard let hookName = try fields.string("hook") else { throw fields.error("no hook") }
        guard let hook = Hook(abiName: hookName) else { throw fields.error("unknown hook \(hookName)") }
        var colorSpace: NodeColorSpace?
        if let name = try fields.string("colorSpace") {
            guard let space = NodeColorSpace(rawValue: name) else { throw fields.error("unknown colorSpace \(name)") }
            colorSpace = space
        }
        let qualityLevels = try fields.int("qualityLevels") ?? 1
        guard qualityLevels >= 1 else { throw fields.error("qualityLevels below 1") }
        try self.init(
            id: id,
            hook: hook,
            isPointwise: fields.bool("isPointwise") ?? false,
            readsInput: fields.bool("readsInput") ?? true,
            colorSpace: colorSpace,
            qualityLevels: qualityLevels,
            properties: fields.strings("properties") ?? [],
            bindings: fields.strings("bindings") ?? [],
            savedTexture: fields.string("savedTexture")
        )
    }
}

extension NodeContext {
    /// FlowDisplayNode.configure's `context`.
    package init(json: String) throws(ModuleError) {
        let fields = try JSONFields(json, "context", nullIsMissing: true)
        guard let hookName = try fields.string("hook"), let hook = Hook(abiName: hookName) else { throw fields.error("hook") }
        guard let nativeSize = try fields.object("nativeSize").flatMap(PixelSize.init(json:)) else { throw fields.error("nativeSize") }
        guard let scaledSize = try fields.object("scaledSize").flatMap(PixelSize.init(json:)) else { throw fields.error("scaledSize") }
        var bindings: [String: NodeSpec] = [:]
        for (name, value) in try fields.object("bindings") ?? [:] {
            guard let spec = (value as? [String: Any]).flatMap(NodeSpec.init(json:)) else { throw fields.error("binding \(name)") }
            bindings[name] = spec
        }
        try self.init(
            hook: hook,
            nativeSize: nativeSize,
            scaledSize: scaledSize,
            properties: (fields.object("properties") ?? [:]).mapValues(PropertyValue.init(json:)),
            sourcePeak: fields.double("sourcePeak"),
            targetPeak: fields.double("targetPeak"),
            bindings: bindings,
            arguments: (fields.object("arguments") ?? [:]).mapValues(PropertyValue.init(json:))
        )
    }

    /// As Flow writes it.
    package var abiJSON: String {
        jsonText([
            "hook": hook.abiName ?? "",
            "nativeSize": nativeSize.json,
            "scaledSize": scaledSize.json,
            "properties": properties.mapValues(\.json),
            "sourcePeak": sourcePeak ?? NSNull(),
            "targetPeak": targetPeak ?? NSNull(),
            "bindings": bindings.mapValues(\.json),
            "arguments": arguments.mapValues(\.json),
        ])
    }
}

extension PixelSize {
    init?(json: [String: Any]) {
        guard let width = (json["width"] as? NSNumber)?.intValue, let height = (json["height"] as? NSNumber)?.intValue else { return nil }
        self.init(width: width, height: height)
    }

    var json: [String: Any] { ["width": width, "height": height] }
}

extension NodeSpec {
    init?(json: [String: Any]) {
        guard let size = PixelSize(json: json),
              let code = (json["pixelFormat"] as? NSNumber)?.int32Value,
              let format = TextureFormat(abiCode: code),
              let offset = json["offset"] as? [String: Any],
              let x = (offset["x"] as? NSNumber)?.doubleValue,
              let y = (offset["y"] as? NSNumber)?.doubleValue
        else { return nil }
        self.init(size: size, pixelFormat: format, offset: SIMD2(x, y))
    }

    var json: [String: Any] {
        size.json.merging(["pixelFormat": Int(pixelFormat.abiCode), "offset": ["x": offset.x, "y": offset.y]]) { $1 }
    }
}

extension PropertyValue {
    /// From what JSONSerialization read; a number with a fraction or an exponent is a `double`.
    init(json: Any) {
        switch json {
        case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID():
            self = .bool(number.boolValue)
        case let number as NSNumber:
            self = CFNumberIsFloatType(number) ? .double(number.doubleValue) : .int(number.intValue)
        case let string as String:
            self = .string(string)
        case let array as [Any]:
            self = .array(array.map(Self.init(json:)))
        case let object as [String: Any]:
            self = .object(object.mapValues(Self.init(json:)))
        default:
            self = .null
        }
    }

    var json: Any {
        switch self {
        case .null: NSNull()
        case .bool(let value): value
        case .int(let value): value
        case .double(let value): value
        case .string(let value): value
        case .array(let values): values.map(\.json)
        case .object(let values): values.mapValues(\.json)
        }
    }
}

/// `object` as compact JSON; `{}` for what JSON cannot hold, such as NaN, on which JSONSerialization raises.
func jsonText(_ object: [String: Any]) -> String {
    guard JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    else { return "{}" }
    return String(decoding: data, as: UTF8.self)
}

/// Typed reads of a JSON object's keys: a missing key is `nil`, one of another type an error; `null` is `nil` only with
/// `nullIsMissing` (contexts), as Flow rejects it in descriptors.
struct JSONFields {
    let object: [String: Any]
    let what: String
    let nullIsMissing: Bool

    init(_ json: String, _ what: String, nullIsMissing: Bool = false) throws(ModuleError) {
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            throw ModuleError(.failed, "\(what): not a JSON object")
        }
        self.init(object: object, what, nullIsMissing: nullIsMissing)
    }

    init(object: [String: Any], _ what: String, nullIsMissing: Bool = false) {
        self.object = object
        self.what = what
        self.nullIsMissing = nullIsMissing
    }

    func error(_ message: String) -> ModuleError {
        ModuleError(.failed, "\(what): \(message)")
    }

    func string(_ key: String) throws(ModuleError) -> String? {
        try value(key, "a string") { $0 as? String }
    }

    func strings(_ key: String) throws(ModuleError) -> [String]? {
        try value(key, "an array of strings") { $0 as? [String] }
    }

    func object(_ key: String) throws(ModuleError) -> [String: Any]? {
        try value(key, "an object") { $0 as? [String: Any] }
    }

    func bool(_ key: String) throws(ModuleError) -> Bool? {
        try value(key, "a boolean") { value in
            guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
            return number.boolValue
        }
    }

    func int(_ key: String) throws(ModuleError) -> Int? {
        try value(key, "an integer") { value in
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            // Not through Double, which cannot hold Int.max; the comparison refuses an unsigned one above it.
            guard !CFNumberIsFloatType(number) else { return Int(exactly: number.doubleValue) }
            return number == NSNumber(value: number.int64Value) ? number.intValue : nil
        }
    }

    func double(_ key: String) throws(ModuleError) -> Double? {
        try value(key, "a number") { value in
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            return number.doubleValue
        }
    }

    private func value<Value>(_ key: String, _ type: String, _ cast: (Any) -> Value?) throws(ModuleError) -> Value? {
        guard let value = object[key], !(nullIsMissing && value is NSNull) else { return nil }
        guard let cast = cast(value) else { throw error("\(key) is not \(type)") }
        return cast
    }
}
