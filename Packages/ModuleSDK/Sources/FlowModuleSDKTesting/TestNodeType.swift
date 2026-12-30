import Darwin
import FlowModuleABI
public import FlowModuleSDK
import Foundation
import Synchronization

/// A `FlowNodeType` the module registered, read and checked as Flow reads it; its nodes are `TestDisplayNode`s, or
/// `TestFilterNode`s for the Frame Graph.
// @unchecked Sendable: immutable; the ABI lets the type's functions run on the threads it names.
public final class TestNodeType: @unchecked Sendable {
    public let id: String
    public let title: String
    public let graph: NodeGraph
    /// What Flow read from `parameters`' JSON.
    public let parameters: [NodeParameter]
    private let type: ModuleObject<FlowNodeType>
    /// What every node id starts with: the module's id and a dot.
    private let idPrefix: String
    /// Why `display.node`, `display.node.metal4`, `display.sampler.metal4`, `frame.node.metal4`, or
    /// `frame.node.window` cannot be used, if it cannot.
    private let displayRefusal: ModuleError?
    private let metal4Refusal: ModuleError?
    private let samplerRefusal: ModuleError?
    private let frameMetal4Refusal: ModuleError?
    private let frameWindowRefusal: ModuleError?
    private let usesState: Bool
    private let lifetime: ModuleLifetime

    /// Reads `vtable`'s strings, valid only during registration; `refusal` is why a capability cannot be used, if it
    /// cannot.
    init(
        id: String,
        vtable: FlowNodeType,
        idPrefix: String,
        refusal: (Capability) -> ModuleError?,
        lifetime: ModuleLifetime
    ) throws(ModuleError) {
        try require([("make", vtable.make != nil)], in: "FlowNodeType")
        switch vtable.graph {
        case FLOW_NODE_GRAPH_DISPLAY:
            graph = .display
        case FLOW_NODE_GRAPH_FRAME:
            if let frameRefusal = refusal(.frameNode) { throw frameRefusal }
            graph = .frame
        default:
            throw ModuleError(.failed, "graph \(vtable.graph)")
        }
        let title = vtable.title.string
        guard !title.isEmpty else { throw ModuleError(.failed, "no title") }
        let parameters = try NodeParameter.parameters(json: vtable.parameters.string)
        if let problem = parameters.problem(ofType: id) { throw ModuleError(.failed, problem) }
        self.id = id
        self.title = title
        self.parameters = parameters
        type = ModuleObject(vtable, lifetime: lifetime)
        self.idPrefix = idPrefix
        displayRefusal = refusal(.displayNode)
        metal4Refusal = refusal(.displayNodeMetal4)
        samplerRefusal = refusal(.displaySamplerMetal4)
        frameMetal4Refusal = refusal(.frameNodeMetal4)
        frameWindowRefusal = refusal(.frameNodeWindow)
        usesState = refusal(.displayNodeState) == nil
        self.lifetime = lifetime
    }

    /// `arguments` as Flow passes an entry's: each parameter's value normalized, or its default if missing or not of its
    /// kind.
    public func normalize(_ arguments: [String: PropertyValue]) -> [String: PropertyValue] {
        Dictionary(uniqueKeysWithValues: parameters.map { parameter in
            (parameter.name, arguments[parameter.name].flatMap(parameter.normalize) ?? parameter.defaultValue)
        })
    }

    /// Makes an entry's nodes as Flow does: with `arguments` normalized, on a thread other than the main one, which this
    /// waits for. For a type of the Display Graph.
    public func make(_ arguments: [String: PropertyValue] = [:]) throws(ModuleError) -> [TestDisplayNode] {
        guard graph == .display else { throw ModuleError(.failed, "\(id) is of the Frame Graph: call makeFilterNodes") }
        return try makeOffMain(arguments).display
    }

    /// As `make`, for a type of the Frame Graph.
    public func makeFilterNodes(_ arguments: [String: PropertyValue] = [:]) throws(ModuleError) -> [TestFilterNode] {
        guard graph == .frame else { throw ModuleError(.failed, "\(id) is of the Display Graph: call make") }
        return try makeOffMain(arguments).frame
    }

    private func makeOffMain(_ arguments: [String: PropertyValue]) throws(ModuleError) -> MadeNodes {
        let arguments = normalize(arguments)
        let result = Mutex<Result<MadeNodes, ModuleError>?>(nil)
        let done = DispatchSemaphore(value: 0)
        Thread { [self] in
            result.withLock { $0 = Result { () throws(ModuleError) in try makeHere(arguments) } }
            done.signal()
        }.start()
        done.wait()
        // swiftlint:disable:next force_unwrapping - Set before the signal.
        return try result.withLock { $0! }.get()
    }

    /// As Flow asks when an entry's arguments change, on the main thread: whether `nodes`, which `make` returned for it,
    /// take `arguments` (normalized) instead of a new `make`; if so, they hold them as their `arguments`.
    @MainActor
    public func update(_ nodes: [TestDisplayNode], with arguments: [String: PropertyValue]) -> Bool {
        let arguments = normalize(arguments)
        guard let update = type.vtable.update else { return false }
        let contexts = nodes.map(\.ctx)
        let json = arguments.argumentsJSON
        let updated = contexts.withUnsafeBufferPointer { contexts in
            withFlowStr(json) { update(type.vtable.ctx, contexts.baseAddress, UInt32(contexts.count), $0) != 0 }
        }
        if updated { nodes.forEach { $0.arguments = arguments } }
        return updated
    }

    private func makeHere(_ arguments: [String: PropertyValue]) throws(ModuleError) -> MadeNodes {
        let sink = Sink(type: self, arguments: arguments)
        var flow = FlowNodeSink.empty()
        flow.ctx = Unmanaged.passUnretained(sink).toOpaque()
        flow.add_display_node = { ctx, id, node, failure in
            Sink.report(failure) { () throws(ModuleError) in
                // swiftlint:disable:next force_unwrapping - This sink's address.
                try Unmanaged<Sink>.fromOpaque(ctx!).takeUnretainedValue().add(id: id.string, node)
            }
        }
        flow.add_frame_node = { ctx, id, node, failure in
            Sink.report(failure) { () throws(ModuleError) in
                // swiftlint:disable:next force_unwrapping - This sink's address.
                try Unmanaged<Sink>.fromOpaque(ctx!).takeUnretainedValue().add(id: id.string, node)
            }
        }
        let json = arguments.argumentsJSON
        let vtable = type.vtable
        let made = Result { () throws(ModuleError) in
            try withExtendedLifetime(sink) { () throws(ModuleError) in
                try checked { error in withFlowStr(json) { vtable.make?(vtable.ctx, $0, &flow, error) ?? FLOW_ERROR_FAILED } }
            }
        }
        let nodes = sink.nodes.withLock { $0 }
        try made.get()
        return nodes
    }

    /// The FlowNodeSink of one `make`.
    // @unchecked Sendable: `nodes` is a Mutex; the module may add from any thread during `make`.
    private final class Sink: @unchecked Sendable {
        let type: TestNodeType
        let arguments: [String: PropertyValue]
        let nodes = Mutex(MadeNodes())

        init(type: TestNodeType, arguments: [String: PropertyValue]) {
            self.type = type
            self.arguments = arguments
        }

        /// `add`'s code, with its message in `failure`.
        static func report(_ failure: UnsafeMutablePointer<FlowError>?, _ add: () throws(ModuleError) -> Void) -> Int32 {
            do throws(ModuleError) {
                try add()
                return FLOW_OK
            } catch {
                HostState.set(failure, error.message)
                return error.code.rawValue
            }
        }

        /// As Flow's sink: the node's size and graph.
        private func check<VTable>(_ node: UnsafePointer<VTable>?, graph: NodeGraph) throws(ModuleError) -> UnsafePointer<VTable> {
            guard let node else { throw ModuleError(.failed, "NULL argument") }
            let size = UnsafeRawPointer(node).load(as: UInt32.self)
            guard size > 2 * MemoryLayout<UnsafeRawPointer>.size else {
                let name = String(String(describing: VTable.self).prefix { $0 != "_" })
                throw ModuleError(.failed, "\(name).size is \(size); set it to sizeof(\(name))")
            }
            guard graph == type.graph else {
                let name = { (graph: NodeGraph) in graph == .frame ? "Frame Graph" : "Display Graph" }
                throw ModuleError(.failed, "a \(name(graph)) node for a node type of the \(name(type.graph))")
            }
            return node
        }

        private func check(id: String) throws(ModuleError) {
            guard id.hasPrefix(type.idPrefix), id.count > type.idPrefix.count else {
                throw ModuleError(.failed, "component id \"\(id)\" must start with \"\(type.idPrefix)\" (the manifest's id and a dot)")
            }
        }

        /// A Frame Graph node, as Flow reads one.
        func add(id: String, _ node: UnsafePointer<FlowFrameNode>?) throws(ModuleError) {
            let node = try check(node, graph: .frame)
            try check(id: id)
            let made = try TestFilterNode(
                id: id,
                vtable: FlowFrameNode(reading: node),
                metal4Refusal: type.frameMetal4Refusal,
                windowRefusal: type.frameWindowRefusal,
                lifetime: type.lifetime,
                maker: type.type
            )
            nodes.withLock { $0.frame.append(made) }
        }

        /// As Flow's sink: the node's capabilities and id, then what `register_display_node` checks.
        func add(id: String, _ node: UnsafePointer<FlowDisplayNode>?) throws(ModuleError) {
            let node = try check(node, graph: .display)
            if let refusal = type.displayRefusal { throw refusal }
            try check(id: id)
            let made = try TestDisplayNode(
                id: id,
                vtable: FlowDisplayNode(reading: node),
                metal4Refusal: type.metal4Refusal,
                samplerRefusal: type.samplerRefusal,
                usesState: type.usesState,
                lifetime: type.lifetime,
                maker: type.type,
                arguments: arguments
            )
            nodes.withLock { $0.display.append(made) }
        }
    }
}

/// The nodes of one `make`.
private struct MadeNodes {
    var display: [TestDisplayNode] = []
    var frame: [TestFilterNode] = []
}
