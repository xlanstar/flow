import FlowModuleABI
import FlowModuleAPI
import FlowPlayerAPI
import Foundation
import Synchronization

/// The module's FlowNodeType as a `NodeType`: `make` wraps each node the module adds to its FlowNodeSink, a Display Graph
/// node as `register_display_node` does.
// @unchecked Sendable: immutable; the ABI lets the module's functions run on the threads it names.
final class NativeNodeType: NodeType, @unchecked Sendable {
    let id: String
    let title: LocalizedStringResource
    let parameters: [NodeParameter]
    let graph: NodeGraph
    private let type: ModuleObject<FlowNodeType>
    /// What every node id starts with: the module's id and a dot.
    private let idPrefix: String
    /// Why `display.node` cannot be used, if it cannot.
    private let displayRefusal: String?
    private let capabilities: DisplayNodeCapabilities
    /// Why `frame.node.metal4` cannot be used, if it cannot.
    private let frameMetal4Refusal: String?
    /// Why `frame.node.window` cannot be used, if it cannot.
    private let frameWindowRefusal: String?
    private let releases: MainThreadRelease
    private let lifetime: ModuleLifetime

    var runtime: RuntimeID { RuntimeID(FLOW_RUNTIME_METAL4) }

    /// Reads `type` as `register_node_type` received it, with the capabilities of `registry`.
    @MainActor
    init(id: String, type: ModuleObject<FlowNodeType>, registry: NativeRegistry) throws(NativeModuleError) {
        let vtable = type.vtable
        guard vtable.make != nil else { throw .missingFunction("FlowNodeType.make") }
        switch vtable.graph {
        case FLOW_NODE_GRAPH_DISPLAY:
            graph = .display
        case FLOW_NODE_GRAPH_FRAME:
            if let refusal = registry.refusal(of: FLOW_CAP_FRAME_NODE) { throw .incompatible(refusal) }
            graph = .frame
        default:
            throw .invalid("graph \(vtable.graph)")
        }
        let title = vtable.title.string
        guard !title.isEmpty else { throw .invalid("no title") }
        self.id = id
        // Module titles are English, not translated.
        self.title = LocalizedStringResource(String.LocalizationValue(title))
        parameters = try NodeParameter.parameters(json: vtable.parameters.string)
        self.type = type
        idPrefix = registry.idPrefix
        displayRefusal = registry.refusal(of: FLOW_CAP_DISPLAY_NODE)
        capabilities = DisplayNodeCapabilities(registry)
        frameMetal4Refusal = registry.refusal(of: FLOW_CAP_FRAME_NODE_METAL4)
        frameWindowRefusal = registry.refusal(of: FLOW_CAP_FRAME_NODE_WINDOW)
        releases = registry.releases
        lifetime = registry.lifetime.takeUnretainedValue()
        // Here rather than in the registry, whose check stops Flow: it guards built-in types.
        if let parameterProblem { throw .invalid(parameterProblem) }
    }

    func make(_ arguments: [String: PropertyValue]) throws -> [any RenderNode] {
        let json = try Self.json(arguments)
        let vtable = type.vtable
        let sink = Sink(type: self, arguments: json)
        var flow = FlowNodeSink.empty()
        flow.ctx = Unmanaged.passUnretained(sink).toOpaque()
        flow.add_display_node = { ctx, id, node, error in
            NativeRegistry.report(into: error, Sink.add(ctx, id, node, graph: .display) { sink, id, node throws(NativeModuleError) in
                try sink.type.wrap(id: id, node, arguments: sink.arguments)
            })
        }
        flow.add_frame_node = { ctx, id, node, error in
            NativeRegistry.report(into: error, Sink.add(ctx, id, node, graph: .frame) { sink, id, node throws(NativeModuleError) in
                try sink.type.wrap(id: id, node)
            })
        }
        let (code, message) = withExtendedLifetime(sink) {
            withFlowStr(json) { json in withModuleError { vtable.make?(vtable.ctx, json, &flow, $0) ?? FLOW_ERROR_FAILED } }
        }
        guard code == FLOW_OK else { throw NativeModuleError.failed(code: code, message: message) }
        return sink.nodes.withLock { $0 }
    }

    @MainActor
    func update(_ nodes: [any RenderNode], with arguments: [String: PropertyValue]) -> Bool {
        let vtable = type.vtable
        guard let update = vtable.update, let json = try? Self.json(arguments) else { return false }
        let contexts = nodes.map { ($0 as? NativeShaderNode)?.ctx }
        return contexts.withUnsafeBufferPointer { contexts in
            withFlowStr(json) { update(vtable.ctx, contexts.baseAddress, UInt32(contexts.count), $0) != 0 }
        }
    }

    /// Wraps a node `make` added for an entry of `arguments`; it holds the type, so the type's `destroy` comes after the
    /// node's.
    private func wrap(id: String, _ vtable: FlowDisplayNode, arguments: String) throws(NativeModuleError) -> any RenderNode {
        if let displayRefusal { throw .incompatible(displayRefusal) }
        if let problem = NativeRegistry.idProblem(id, prefix: idPrefix) { throw .invalid(problem) }
        let node = ModuleObject(vtable, lifetime: lifetime, maker: type)
        do {
            return try NativeDisplayNode.make(id: id, node: node, capabilities: capabilities, arguments: arguments, releases: releases)
        } catch {
            node.disown()
            throw error
        }
    }

    /// As `wrap(id:_:arguments:)`, for a Frame Graph node; only a Frame Graph type gets here, so `frame.node` is used.
    private func wrap(id: String, _ vtable: FlowFrameNode) throws(NativeModuleError) -> any RenderNode {
        if let problem = NativeRegistry.idProblem(id, prefix: idPrefix) { throw .invalid(problem) }
        let node = ModuleObject(vtable, lifetime: lifetime, maker: type)
        do {
            return try NativeFrameNode.make(
                id: id, node: node, metal4Refusal: frameMetal4Refusal, windowRefusal: frameWindowRefusal, releases: releases
            )
        } catch {
            node.disown()
            throw error
        }
    }

    /// `arguments` as the JSON object `make` and `update` take.
    private static func json(_ arguments: [String: PropertyValue]) throws(NativeModuleError) -> String {
        let object = arguments.mapValues(\.jsonObject)
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        else { throw .invalid("the arguments are not valid JSON") }
        return String(decoding: data, as: UTF8.self)
    }

    /// The FlowNodeSink of one `make`.
    // @unchecked Sendable: `type` is, and `nodes` a Mutex: the module may add from any thread during `make`.
    private final class Sink: @unchecked Sendable {
        let type: NativeNodeType
        /// The entry's, as JSON.
        let arguments: String
        let nodes = Mutex<[any RenderNode]>([])

        init(type: NativeNodeType, arguments: String) {
            self.type = type
            self.arguments = arguments
        }

        /// `add_display_node` and `add_frame_node`: `wrap` makes the node, of `graph`, which must be the type's.
        static func add<VTable: ModuleVTable>(
            _ ctx: UnsafeMutableRawPointer?,
            _ id: FlowStr,
            _ node: UnsafePointer<VTable>?,
            graph: NodeGraph,
            wrap: (Sink, String, VTable) throws(NativeModuleError) -> any RenderNode
        ) -> (code: Int32, message: String?) {
            guard let ctx, let node else { return (FLOW_ERROR_FAILED, "NULL argument") }
            if let problem = NativeRegistry.unsetSize(node) { return (FLOW_ERROR_FAILED, problem) }
            let sink = Unmanaged<Sink>.fromOpaque(ctx).takeUnretainedValue()
            guard graph == sink.type.graph else { return (FLOW_ERROR_FAILED, NodeGraph.mismatch(node: graph, type: sink.type.graph)) }
            do {
                let wrapped = try wrap(sink, id.string, VTable(reading: node))
                sink.nodes.withLock { $0.append(wrapped) }
                return (FLOW_OK, nil)
            } catch {
                return NativeRegistry.failure(error)
            }
        }
    }
}

extension NodeGraph {
    /// Why a type of the graph `type` cannot add a node of `node`.
    static func mismatch(node: Self, type: Self) -> String {
        "a \(node.name) node for a node type of the \(type.name)"
    }

    private var name: String {
        self == .frame ? "Frame Graph" : "Display Graph"
    }
}

extension NodeParameter {
    /// FlowNodeType.parameters: a JSON array of objects as MCP lists them in `render.node-types`; empty for none.
    static func parameters(json: String) throws(NativeModuleError) -> [NodeParameter] {
        guard !json.isEmpty else { return [] }
        guard let array = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [Any] else {
            throw .invalid("parameters: not a JSON array")
        }
        var parameters: [NodeParameter] = []
        for (index, element) in array.enumerated() {
            guard let object = element as? [String: Any] else { throw .invalid("parameters: \(index) is not an object") }
            try parameters.append(NodeParameter(object: object, index: index))
        }
        return parameters
    }

    private init(object: [String: Any], index: Int) throws(NativeModuleError) {
        guard let name = try JSONFields(object: object, "parameter \(index)").string("name") else {
            throw .invalid("parameter \(index): no name")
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
        // A default outside the range or the choices is `NodeType.parameterProblem`'s.
        self.init(name: name, title: LocalizedStringResource(String.LocalizationValue(title)), kind: kind, defaultValue: defaultValue)
    }

    /// Bounds as numbers, also of an integer: `NodeType.parameterProblem` checks that they round within `Int`.
    private static func range(_ fields: JSONFields) throws(NativeModuleError) -> ClosedRange<Double> {
        guard let minimum = try fields.double("minimum"), let maximum = try fields.double("maximum") else {
            throw fields.error("no minimum or maximum")
        }
        guard minimum <= maximum else { throw fields.error("minimum is above maximum") }
        return minimum...maximum
    }
}
