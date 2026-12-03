public import FlowPlayerAPI

/// A `//!PARAM` as a node parameter: the fields of `NodeParameter`, with a plain-text title, so a node type can list it
/// one to one.
public struct UserShaderNodeParameter: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case number(ClosedRange<Double>, isInteger: Bool)
        /// An `ENUM`; the value is the choice's name.
        case choice([String])
    }

    public var name: String
    /// `//!DESC`, else the name.
    public var title: String
    public var kind: Kind
    public var defaultValue: PropertyValue

    public init(name: String, title: String, kind: Kind, defaultValue: PropertyValue) {
        self.name = name
        self.title = title
        self.kind = kind
        self.defaultValue = defaultValue
    }
}

extension UserShaderParameter {
    /// `float` is a number, `int` and `uint` are integers, `ENUM` is a choice.
    public var nodeParameter: UserShaderNodeParameter {
        let kind: UserShaderNodeParameter.Kind
        let initial: PropertyValue
        if choices.isEmpty {
            kind = .number(minimum...maximum, isInteger: type != .float)
            initial = type == .float ? .double(defaultValue) : .int(Int(defaultValue))
        } else {
            kind = .choice(choices)
            initial = .string(choices[Int(defaultValue)])
        }
        return UserShaderNodeParameter(name: name, title: title ?? name, kind: kind, defaultValue: initial)
    }

    /// The value a `render.user-shader-opts` entry sets, as `UserShader.variable` and the preamble take it: numbers
    /// clamped to the range and rounded for integer types, a choice by name or index; the default for anything else.
    public func value(_ property: PropertyValue?) -> Double {
        let number: Double? = switch property {
        case .double(let value): value
        case .int(let value): Double(value)
        case .string(let name): choices.firstIndex(of: name).map(Double.init)
        default: nil
        }
        return normalized(number)
    }
}
