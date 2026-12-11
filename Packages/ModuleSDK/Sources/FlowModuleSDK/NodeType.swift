import FlowModuleABI
import Foundation

/// A parameter of a node type: a key of its entries, which Flow's editor shows as a control.
public struct NodeParameter: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        /// Clamped to the range, which must be finite; `isInteger` rounds to an integer, so its bounds must round within
        /// `Int`.
        case number(ClosedRange<Double>, isInteger: Bool)
        case bool
        /// One of these strings.
        case choice([String])
    }

    /// Its key in an entry; neither `type` nor `bypass`.
    public var name: String
    /// English.
    public var title: String
    public var kind: Kind
    /// Of `kind`, as an entry holds it: `.int` for an integer, `.double` for another number, `.bool`, or a `.string`
    /// among the choices.
    public var defaultValue: PropertyValue

    public init(name: String, title: String, kind: Kind, defaultValue: PropertyValue) {
        self.name = name
        self.title = title
        self.kind = kind
        self.defaultValue = defaultValue
    }
}

/// A kind of node users add to `render.display-nodes` or `render.frame-nodes` by its `graph`, each entry an instance with
/// its own arguments, e.g. a shader with its settings (`ComponentRegistry.register(_:)`, capability `.nodeType`; its
/// nodes need `.displayNode` and `.displayNodeMetal4`, its samplers `.displaySamplerMetal4`, its filter nodes
/// `.frameNode` and `.frameNodeMetal4`). Flow lists it in `render.node-types`; its entries' nodes run in the order of the
/// list, within their hook in the Display Graph.
///
/// ```swift
/// struct Passes: NodeType {
///     let id: String
///     var title: String { "Passes" }
///     var parameters: [NodeParameter] {
///         [NodeParameter(name: "count", title: "Count", kind: .number(1...3, isInteger: true), defaultValue: .int(1))]
///     }
///
///     func make(_ arguments: [String: PropertyValue]) throws -> [any RenderNode] {
///         (0..<Int(arguments["count"]?.double ?? 1)).map { _ in MyNode(id: id) }
///     }
/// }
/// ```
public protocol NodeType: Sendable {
    /// What entries name in `type`: the module's id, a dot, and a name (`ModuleHost.componentID(_:)`).
    var id: String { get }
    /// English, shown where users add entries.
    var title: String { get }
    /// The graph its entries run in; `.display` by default.
    var graph: NodeGraph { get }
    /// Keys of its entries besides `type` and `bypass`, in order.
    var parameters: [NodeParameter] { get }
    /// Any thread but the main one, possibly several at once; may block, e.g. to compile. The nodes of an entry from its
    /// `arguments` (one per parameter, keyed by name, normalized by `parameters`), in the order they run: for `.display`
    /// each a `Metal4ShaderNode` or a `Metal4SamplerNode`, run within its hook, for `.frame` each a `Metal4FilterNode`.
    /// Their ids start with the module's id and a dot, and entries may share them. Throw to leave the entry out; Flow's
    /// statistics show why. Flow keeps the nodes until it no longer uses the entry's, e.g. once it is removed, and makes
    /// a Frame Graph entry again each time it builds the graph, e.g. for each file it opens.
    func make(_ arguments: [String: PropertyValue]) throws -> [any RenderNode]
    /// `.display` only. Main thread; must not block: whether `nodes`, which `make` returned for an entry, take its changed
    /// `arguments` instead of being made again; `false` by default. They then receive them in `NodeContext.arguments` and
    /// must not change what `encode` reads, which an earlier plan may still use.
    @MainActor func update(_ nodes: [any RenderNode], with arguments: [String: PropertyValue]) -> Bool
}

extension NodeType {
    public var graph: NodeGraph { .display }
}

@MainActor
extension NodeType {
    public func update(_ nodes: [any RenderNode], with arguments: [String: PropertyValue]) -> Bool {
        false
    }
}

extension ComponentRegistry {
    /// Needs `.nodeType`, and `.frameNode` for `NodeGraph.frame`. Throws `.failed` if Flow refuses `parameters`, e.g. two
    /// of one name, and `.duplicate` if a type of the id is registered.
    public func register(_ type: some NodeType) throws(ModuleError) {
        let arena = ABIArena()
        var flow = NodeTypeBridge.vtable(type, host: host, passesState: passesState)
        flow.title = arena.str(type.title)
        flow.parameters = arena.str(type.parameters.abiJSON)
        try withExtendedLifetime(arena) { () throws(ModuleError) in try register(vtable.register_node_type, flow, id: type.id) }
    }
}

/// A type as the FlowNodeType Flow calls; `ctx` holds it until `destroy`. An existential rather than generic: `make`
/// and `update` are not on the data plane.
final class NodeTypeBridge: Sendable {
    let type: any NodeType
    let host: ModuleHost
    /// Both sides list `.displayNodeState`.
    let passesState: Bool
    /// As registered.
    let parameters: [NodeParameter]

    private init(type: any NodeType, host: ModuleHost, passesState: Bool) {
        self.type = type
        self.host = host
        self.passesState = passesState
        parameters = type.parameters
    }

    /// The type's FlowNodeType, without the `title` and `parameters` that are read only at registration.
    static func vtable(_ type: any NodeType, host: ModuleHost, passesState: Bool) -> FlowNodeType {
        var flow = FlowNodeType.empty()
        flow.ctx = Unmanaged.passRetained(NodeTypeBridge(type: type, host: host, passesState: passesState)).toOpaque()
        flow.graph = type.graph == .frame ? FLOW_NODE_GRAPH_FRAME : FLOW_NODE_GRAPH_DISPLAY
        flow.make = { ctx, arguments, sink, failure in
            let bridge = contextObject(ctx, as: NodeTypeBridge.self)
            do {
                guard let pointer = sink else { throw ModuleError(.failed, "no sink") }
                let sink = FlowNodeSink(reading: pointer)
                for node in try bridge.type.make(bridge.arguments(json: arguments.string)) {
                    try bridge.pass(node, to: sink)
                }
                return FLOW_OK
            } catch {
                return bridge.host.fail(failure, error)
            }
        }
        // Flow asks only Display Graph types.
        if type.graph == .display {
            flow.update = { ctx, nodes, count, arguments in
                let bridge = contextObject(ctx, as: NodeTypeBridge.self)
                guard let nodes, let arguments = try? bridge.arguments(json: arguments.string) else { return 0 }
                let shaderNodes = (0..<Int(count)).map { contextObject(nodes[$0], as: ShaderNodeBridge.self).node }
                // Flow calls `update` on the main thread.
                return MainActor.assumeIsolated { bridge.type.update(shaderNodes, with: arguments) } ? 1 : 0
            }
        }
        flow.destroy = releaseContext
        return flow
    }

    /// Adds `node` of an entry to `sink`, if of the type's graph, with Flow's message otherwise.
    private func pass(_ node: any RenderNode, to sink: FlowNodeSink) throws(ModuleError) {
        switch (type.graph, node) {
        case (.display, let node as any ShaderNode):
            guard let add = sink.add_display_node else { throw ModuleError(.incompatible, "Flow cannot add display nodes") }
            try ShaderNodeBridge.pass(node, host: host, passesState: passesState, parameters: parameters) { add(sink.ctx, $0, $1, $2) }
        case (.frame, let node as any FilterNode):
            guard let add = sink.add_frame_node else { throw ModuleError(.incompatible, "Flow cannot add frame nodes") }
            try FilterNodeBridge.pass(node, host: host) { add(sink.ctx, $0, $1, $2) }
        case (.display, _):
            throw ModuleError(.failed, "a Frame Graph node for a node type of the Display Graph")
        case (.frame, _):
            throw ModuleError(.failed, "a Display Graph node for a node type of the Frame Graph")
        }
    }

    /// `make`'s and `update`'s `arguments`.
    func arguments(json: String) throws(ModuleError) -> [String: PropertyValue] {
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            throw ModuleError(.failed, "arguments: not a JSON object")
        }
        return parameters.typed(object.mapValues(PropertyValue.init(json:)))
    }
}
