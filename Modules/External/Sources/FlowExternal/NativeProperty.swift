import FlowPlayerAPI

extension PropertyDescriptor {
    /// From `register_property`'s JSON (flow_module.h); `name` must start with `namePrefix`, the module's id and a dot.
    init(json: String, namePrefix: String) throws(NativeModuleError) {
        let fields = try JSONFields(json, "property")
        guard let name = try fields.string("name") else { throw fields.error("no name") }
        // One namespace across Flow and every module, as for component ids.
        guard name.hasPrefix(namePrefix), name.count > namePrefix.count else {
            throw fields.error(#"name "\#(name)" must start with "\#(namePrefix)" (the manifest's id and a dot)"#)
        }
        guard let summary = try fields.string("summary") else { throw fields.error("no summary") }
        let savable = try fields.bool("savable") ?? false
        switch try fields.string("type") {
        case "bool":
            guard let value = try fields.bool("default") else { throw fields.error("default is not a boolean") }
            self.init(PropertyKey<Bool>(name), default: value, savable: savable, summary: summary)
        case "int":
            guard let value = try fields.int("default") else { throw fields.error("default is not an integer") }
            let range = try Self.range(fields.int("minimum") ?? .min, fields.int("maximum") ?? .max, holding: value, fields)
            self.init(PropertyKey<Int>(name), default: value, savable: savable, summary: summary) { range.clamp($0) }
        case "double":
            guard let value = try fields.double("default") else { throw fields.error("default is not a number") }
            let range = try Self.range(fields.double("minimum") ?? -.infinity, fields.double("maximum") ?? .infinity, holding: value, fields)
            self.init(PropertyKey<Double>(name), default: value, savable: savable, summary: summary) { $0.isFinite ? range.clamp($0) : nil }
        case "string":
            guard let value = try fields.string("default") else { throw fields.error("default is not a string") }
            self.init(PropertyKey<String>(name), default: value, savable: savable, summary: summary)
        case "choice":
            guard let choices = try fields.strings("choices"), !choices.isEmpty else { throw fields.error("no choices") }
            guard let value = try fields.string("default"), choices.contains(value) else {
                throw fields.error("default is not one of the choices")
            }
            self.init(PropertyKey<String>(name), default: value, savable: savable, choices: choices, summary: summary) {
                choices.contains($0) ? $0 : nil
            }
        case let type?:
            throw fields.error("unknown type \(type)")
        case nil:
            throw fields.error("no type")
        }
    }

    private static func range<Bound: Comparable>(
        _ minimum: Bound,
        _ maximum: Bound,
        holding value: Bound,
        _ fields: JSONFields
    ) throws(NativeModuleError) -> ClosedRange<Bound> {
        guard minimum <= maximum else { throw fields.error("minimum is above maximum") }
        guard (minimum...maximum).contains(value) else { throw fields.error("default is outside minimum ... maximum") }
        return minimum...maximum
    }
}

extension ClosedRange {
    fileprivate func clamp(_ value: Bound) -> Bound {
        Swift.min(Swift.max(value, lowerBound), upperBound)
    }
}
