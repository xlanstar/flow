import Foundation

// FlowNodeType.parameters (flow_module.h) and Flow's checks of them. The registry writes the JSON; FlowModuleSDKTesting
// reads, checks, and normalizes as Flow does, with its messages.

extension [NodeParameter] {
    package var abiJSON: String {
        let objects = map(\.abiJSONObject)
        guard let data = try? JSONSerialization.data(withJSONObject: objects, options: [.sortedKeys]) else { return "[]" }
        return String(decoding: data, as: UTF8.self)
    }

    /// Why Flow refuses these parameters of the type `id` (`NodeType.parameterProblem`); `nil` if it takes them.
    package func problem(ofType id: String) -> String? {
        let names = map(\.name)
        if Set(names).count != names.count { return "Node type \(id) has parameters of the same name" }
        if names.contains("type") || names.contains("bypass") { return "Node type \(id) has a parameter named type or bypass" }
        for parameter in self {
            if case .number(let range, let isInteger) = parameter.kind,
               !range.lowerBound.isFinite || !range.upperBound.isFinite
               || isInteger && (Int(exactly: range.lowerBound.rounded()) == nil || Int(exactly: range.upperBound.rounded()) == nil) {
                return "Range of \(id).\(parameter.name) is not finite or not within Int"
            }
            if parameter.normalize(parameter.defaultValue) != parameter.defaultValue {
                return "Default of \(id).\(parameter.name) does not normalize to itself"
            }
        }
        return nil
    }

    /// `arguments` read from JSON, where Flow writes a whole number as an integer, with each value of a parameter of
    /// kind `.number(_, isInteger: false)` a `.double`, as the parameter holds it.
    func typed(_ arguments: [String: PropertyValue]) -> [String: PropertyValue] {
        var arguments = arguments
        for parameter in self {
            if case .number(_, isInteger: false) = parameter.kind, case .int(let value) = arguments[parameter.name] {
                arguments[parameter.name] = .double(Double(value))
            }
        }
        return arguments
    }
}

extension [String: PropertyValue] {
    /// FlowNodeType.make's and update's `arguments`, as Flow writes them.
    package var argumentsJSON: String {
        jsonText(mapValues(\.json))
    }
}

extension NodeParameter {
    /// JSON has no infinity or NaN: a bound or default that is not finite is left out, which Flow refuses by name.
    var abiJSONObject: [String: Any] {
        var object: [String: Any] = ["name": name, "title": title]
        if case .double(let value) = defaultValue, !value.isFinite {} else { object["default"] = defaultValue.json }
        switch kind {
        case .number(let range, let isInteger):
            object["kind"] = isInteger ? "integer" : "number"
            object["minimum"] = range.lowerBound.isFinite ? range.lowerBound : nil
            object["maximum"] = range.upperBound.isFinite ? range.upperBound : nil
        case .bool:
            object["kind"] = "boolean"
        case .choice(let choices):
            object["kind"] = "choice"
            object["choices"] = choices
        }
        return object
    }

    /// Reads FlowNodeType.parameters as Flow does; empty for none.
    package static func parameters(json: String) throws(ModuleError) -> [NodeParameter] {
        guard !json.isEmpty else { return [] }
        guard let array = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [Any] else {
            throw ModuleError(.failed, "parameters: not a JSON array")
        }
        var parameters: [NodeParameter] = []
        for (index, element) in array.enumerated() {
            guard let object = element as? [String: Any] else { throw ModuleError(.failed, "parameters: \(index) is not an object") }
            try parameters.append(NodeParameter(object: object, index: index))
        }
        return parameters
    }

    private init(object: [String: Any], index: Int) throws(ModuleError) {
        guard let name = try JSONFields(object: object, "parameter \(index)").string("name") else {
            throw ModuleError(.failed, "parameter \(index): no name")
        }
        let fields = JSONFields(object: object, "parameter \(name)")
        guard let title = try fields.string("title") else { throw fields.error("no title") }
        let kind: Kind
        let defaultValue: PropertyValue
        switch try fields.string("kind") {
        case "boolean":
            guard let value = try fields.bool("default") else { throw fields.error("default is not a boolean") }
            (kind, defaultValue) = (.bool, .bool(value))
        case "integer":
            guard let value = try fields.int("default") else { throw fields.error("default is not an integer") }
            (kind, defaultValue) = try (.number(Self.range(fields), isInteger: true), .int(value))
        case "number":
            guard let value = try fields.double("default") else { throw fields.error("default is not a number") }
            (kind, defaultValue) = try (.number(Self.range(fields), isInteger: false), .double(value))
        case "choice":
            guard let choices = try fields.strings("choices"), !choices.isEmpty else { throw fields.error("no choices") }
            guard let value = try fields.string("default") else { throw fields.error("default is not a string") }
            (kind, defaultValue) = (.choice(choices), .string(value))
        case "file":
            throw fields.error("kind file is not accepted: entries of a module's type hold no files")
        case let kind?:
            throw fields.error("unknown kind \(kind)")
        case nil:
            throw fields.error("no kind")
        }
        self.init(name: name, title: title, kind: kind, defaultValue: defaultValue)
    }

    private static func range(_ fields: JSONFields) throws(ModuleError) -> ClosedRange<Double> {
        guard let minimum = try fields.double("minimum"), let maximum = try fields.double("maximum") else {
            throw fields.error("no minimum or maximum")
        }
        guard minimum <= maximum else { throw fields.error("minimum is above maximum") }
        return minimum...maximum
    }

    /// `value` as an entry holds it, a number clamped and rounded per `kind`; `nil` if not of `kind`.
    package func normalize(_ value: PropertyValue) -> PropertyValue? {
        switch kind {
        case .number(let range, let isInteger):
            guard let number = value.double, number.isFinite else { return nil }
            let clamped = min(max(number, range.lowerBound), range.upperBound)
            guard isInteger else { return .double(clamped) }
            return Int(exactly: clamped.rounded()).map(PropertyValue.int)
        case .bool:
            guard case .bool = value else { return nil }
            return value
        case .choice(let choices):
            guard case .string(let choice) = value, choices.contains(choice) else { return nil }
            return value
        }
    }
}
