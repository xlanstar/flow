import Foundation

// The JSON of FlowComponentRegistry.register_property (flow_module.h). The registry writes it; FlowModuleSDKTesting
// reads it, as Flow.

extension PropertyDescriptor {
    package var abiJSON: String {
        var object: [String: Any] = ["name": name, "savable": isSavable, "summary": summary]
        switch kind {
        case .bool(let value):
            object.merge(["type": "bool", "default": value]) { $1 }
        case .int(let value, let range):
            object.merge(["type": "int", "default": value]) { $1 }
            object["minimum"] = range?.lowerBound
            object["maximum"] = range?.upperBound
        case .double(let value, let range):
            // JSON has no infinity or NaN: an infinite bound is the same as none, and a missing default Flow refuses by name.
            object["type"] = "double"
            object["default"] = value.isFinite ? value : nil
            object["minimum"] = range.map(\.lowerBound).flatMap { $0.isFinite ? $0 : nil }
            object["maximum"] = range.map(\.upperBound).flatMap { $0.isFinite ? $0 : nil }
        case .string(let value):
            object.merge(["type": "string", "default": value]) { $1 }
        case .choice(let value, let choices):
            object.merge(["type": "choice", "default": value, "choices": choices]) { $1 }
        }
        return jsonText(object)
    }

    /// Reads it as Flow does, with Flow's messages: `name` must start with `namePrefix`, the module's id and a dot.
    package init(json: String, namePrefix: String) throws(ModuleError) {
        let fields = try JSONFields(json, "property")
        guard let name = try fields.string("name") else { throw fields.error("no name") }
        guard name.hasPrefix(namePrefix), name.count > namePrefix.count else {
            throw fields.error(#"name "\#(name)" must start with "\#(namePrefix)" (the manifest's id and a dot)"#)
        }
        guard let summary = try fields.string("summary") else { throw fields.error("no summary") }
        let savable = try fields.bool("savable") ?? false
        let kind: Kind
        switch try fields.string("type") {
        case "bool":
            guard let value = try fields.bool("default") else { throw fields.error("default is not a boolean") }
            kind = .bool(default: value)
        case "int":
            guard let value = try fields.int("default") else { throw fields.error("default is not an integer") }
            let minimum = try fields.int("minimum"), maximum = try fields.int("maximum")
            let range = try Self.range(minimum ?? .min, maximum ?? .max, holding: value, fields)
            kind = .int(default: value, range: minimum == nil && maximum == nil ? nil : range)
        case "double":
            guard let value = try fields.double("default") else { throw fields.error("default is not a number") }
            let minimum = try fields.double("minimum"), maximum = try fields.double("maximum")
            let range = try Self.range(minimum ?? -.infinity, maximum ?? .infinity, holding: value, fields)
            kind = .double(default: value, range: minimum == nil && maximum == nil ? nil : range)
        case "string":
            guard let value = try fields.string("default") else { throw fields.error("default is not a string") }
            kind = .string(default: value)
        case "choice":
            guard let choices = try fields.strings("choices"), !choices.isEmpty else { throw fields.error("no choices") }
            guard let value = try fields.string("default"), choices.contains(value) else {
                throw fields.error("default is not one of the choices")
            }
            kind = .choice(default: value, choices: choices)
        case let type?:
            throw fields.error("unknown type \(type)")
        case nil:
            throw fields.error("no type")
        }
        self.init(name: name, kind: kind, savable: savable, summary: summary)
    }

    private static func range<Bound: Comparable>(
        _ minimum: Bound,
        _ maximum: Bound,
        holding value: Bound,
        _ fields: JSONFields
    ) throws(ModuleError) -> ClosedRange<Bound> {
        guard minimum <= maximum else { throw fields.error("minimum is above maximum") }
        guard (minimum...maximum).contains(value) else { throw fields.error("default is outside minimum ... maximum") }
        return minimum...maximum
    }
}
