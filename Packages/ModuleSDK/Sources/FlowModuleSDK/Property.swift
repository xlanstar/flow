import FlowModuleABI

/// A property of the module's own (`register_property`), e.g. a node's strength: settings.json, MCP, and input.conf set
/// it, and the module's nodes read it by listing its name in `NodeDescriptor.properties`. Flow removes it when the module
/// is deactivated.
///
/// ```swift
/// try components.register(PropertyDescriptor(
///     name: host.componentID("strength"),
///     kind: .double(default: 40, range: 0...100),
///     savable: true,
///     summary: "Sharpening strength, 0 ... 100 (clamped)."
/// ))
/// ```
public struct PropertyDescriptor: Sendable, Hashable {
    /// The value type and its default, within any limits.
    public enum Kind: Sendable, Hashable {
        case bool(default: Bool)
        /// Values are clamped to `range`.
        case int(default: Int, range: ClosedRange<Int>? = nil)
        /// Values are clamped to `range`.
        case double(default: Double, range: ClosedRange<Double>? = nil)
        case string(default: String)
        /// One of `choices`, as a string.
        case choice(default: String, choices: [String])
    }

    /// The module's id, a dot, and a name, as a component id (`ModuleHost.componentID(_:)`).
    public var name: String
    public var kind: Kind
    /// settings.json may hold it.
    public var isSavable: Bool
    /// One English sentence, e.g. for MCP.
    public var summary: String

    public init(name: String, kind: Kind, savable: Bool = false, summary: String) {
        self.name = name
        self.kind = kind
        isSavable = savable
        self.summary = summary
    }
}

extension ComponentRegistry {
    /// Needs `.vocabularyProperty`; throws `.duplicate` if a property of the name exists.
    public func register(_ property: PropertyDescriptor) throws(ModuleError) {
        guard let function = vtable.register_property else { throw ModuleError(.incompatible, "Flow cannot register properties") }
        let arena = ABIArena()
        let json = arena.str(property.abiJSON)
        try withExtendedLifetime(arena) { () throws(ModuleError) in try host.check { function(vtable.ctx, json, $0) } }
    }
}
