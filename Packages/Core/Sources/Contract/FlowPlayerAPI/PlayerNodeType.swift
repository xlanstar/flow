public import Foundation

/// The graph a node type's instances run in.
public enum NodeGraph: String, Sendable, Hashable {
    case frame
    case display
}

/// A node type modules offer, listed in `render.node-types`: what a `render.frame-nodes` or `render.display-nodes` entry
/// names in `type`; each entry is an instance with its own arguments.
public struct PlayerNodeType: Sendable, Equatable {
    /// An entry's `type`, e.g. `vapoursynth.script`.
    public var id: String
    public var title: LocalizedStringResource
    /// The `RuntimeID` of its nodes, e.g. `vapoursynth`.
    public var runtime: String
    /// The `PlayerModule.id` of the module that offers it.
    public var module: String?
    /// The graph its instances run in; an entry in the other graph's list is left out.
    public var graph: NodeGraph
    /// Keys of its entries besides `type` and `bypass`, in order.
    public var parameters: [NodeParameter]
    /// The names each `.file` parameter takes now, by parameter name: the files imported for it.
    public var files: [String: [String]]
    /// Whether users add its entries; `false` for one a module writes itself, e.g. SVP's, which editors do not offer.
    public var isAddable: Bool

    public init(
        id: String,
        title: LocalizedStringResource,
        runtime: String,
        module: String? = nil,
        graph: NodeGraph = .frame,
        parameters: [NodeParameter] = [],
        files: [String: [String]] = [:],
        isAddable: Bool = true
    ) {
        self.id = id
        self.title = title
        self.runtime = runtime
        self.module = module
        self.graph = graph
        self.parameters = parameters
        self.files = files
        self.isAddable = isAddable
    }

    /// `entry`, of this type, with each parameter normalized (`NodeParameter.normalize`) and a missing one at its
    /// default after the other members; a value of the wrong kind takes the default and its key goes in `invalidKeys`.
    /// Other members stay.
    public func normalize(_ entry: PropertyObject) -> (entry: PropertyObject, invalidKeys: [String]) {
        var entry = entry
        var invalidKeys: [String] = []
        for parameter in parameters {
            guard let value = entry[parameter.name] else {
                entry[parameter.name] = parameter.defaultValue
                continue
            }
            if let normalized = parameter.normalize(value) {
                entry[parameter.name] = normalized
            } else {
                entry[parameter.name] = parameter.defaultValue
                invalidKeys.append(parameter.name)
            }
        }
        return (entry, invalidKeys)
    }
}

/// A parameter of a node type: a key of its entries, which the editor shows as a control.
public struct NodeParameter: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// Clamped to the range; `isInteger` rounds to an integer.
        case number(ClosedRange<Double>, isInteger: Bool)
        case bool
        /// One of these strings.
        case choice([String])
        /// The name of an imported file, `""` for none; never a path, since MCP, the CLI, and `flow://` write the list.
        case file(extensions: [String])
    }

    /// Its key in an entry.
    public var name: String
    public var title: LocalizedStringResource
    public var kind: Kind
    /// Of `kind`.
    public var defaultValue: PropertyValue

    public init(name: String, title: LocalizedStringResource, kind: Kind, defaultValue: PropertyValue) {
        self.name = name
        self.title = title
        self.kind = kind
        self.defaultValue = defaultValue
    }

    /// `value` as an entry holds it, a number clamped and rounded per `kind`; `nil` if not of `kind`, e.g. a string
    /// among none of the choices or a file name that could leave the module's folder.
    public func normalize(_ value: PropertyValue) -> PropertyValue? {
        switch kind {
        case .number(let range, let isInteger):
            guard let number = Double(propertyValue: value), number.isFinite else { return nil }
            let clamped = min(max(number, range.lowerBound), range.upperBound)
            guard isInteger else { return .double(clamped) }
            return Int(exactly: clamped.rounded()).map(PropertyValue.int)
        case .bool:
            return Bool(propertyValue: value).map(PropertyValue.bool)
        case .choice(let choices):
            guard case .string(let choice) = value, choices.contains(choice) else { return nil }
            return value
        case .file:
            guard case .string(let name) = value, !name.contains("/"), !name.hasPrefix(".") else { return nil }
            return value
        }
    }
}

extension PlayerNodeType: PropertyValueConvertible {
    public static var propertyType: PropertyType { .nodeType }

    public init?(propertyValue: PropertyValue) {
        guard case .nodeType(let value) = propertyValue else { return nil }
        self = value
    }

    public var propertyValue: PropertyValue { .nodeType(self) }
    public static var placeholder: PlayerNodeType { PlayerNodeType(id: "", title: "", runtime: "") }
}
