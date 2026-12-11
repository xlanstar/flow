@testable import FlowExternal
import FlowModuleABI
import FlowModuleAPI
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import Synchronization
import Testing

/// `text` as a FlowStr never freed.
private func persistentStr(_ text: String) -> FlowStr {
    FlowStr(data: strdup(text), length: UInt64(text.utf8.count))
}

/// What a `FlowNodeType` made in Swift saw, its `ctx`; its nodes share it.
final class NodeTypeRecord: Sendable {
    /// `node` for each node `destroy`, `type` for the type's, in order.
    let destroys = Mutex<[String]>([])
    /// The addresses of the node contexts, and the arguments, of the last `update`.
    let updated = Mutex<(contexts: [UInt], arguments: String)?>(nil)

    /// Retained, never released: the registrar may destroy the type after the test let go of this.
    var ctx: UnsafeMutableRawPointer { Unmanaged.passRetained(self).toOpaque() }

    static func from(_ ctx: UnsafeMutableRawPointer?) -> NodeTypeRecord {
        // swiftlint:disable:next force_unwrapping - These tests set ctx.
        Unmanaged<NodeTypeRecord>.fromOpaque(ctx!).takeUnretainedValue()
    }
}

/// The type the tests register, outside the main actor: Flow calls its functions on any thread.
private func recorderType(ctx: UnsafeMutableRawPointer, title: String, graph: Int32, parameters: String) -> FlowNodeType {
    var type = FlowNodeType.empty()
    type.ctx = ctx
    type.title = persistentStr(title)
    type.graph = graph
    type.parameters = persistentStr(parameters)
    type.make = { ctx, arguments, sink, error in
        guard let sink, let object = try? JSONSerialization.jsonObject(with: Data(arguments.string.utf8)) as? [String: Any] else {
            return FLOW_ERROR_FAILED
        }
        let descriptor = object["descriptor"] as? String ?? #"{"hook": "main"}"#
        for id in object["ids"] as? [String] ?? [] {
            var node = recorderNode
            node.ctx = ctx
            let code = withFlowStr(descriptor) { descriptor in
                node.descriptor = descriptor
                return withFlowStr(id) { sink.pointee.add_display_node(sink.pointee.ctx, $0, &node, error) }
            }
            if code != FLOW_OK { return code }
        }
        return object["fail"] as? Bool == true ? FLOW_ERROR_FAILED : FLOW_OK
    }
    type.update = { ctx, nodes, count, arguments in
        let contexts = (0..<Int(count)).map { UInt(bitPattern: nodes?[$0]) }
        NodeTypeRecord.from(ctx).updated.withLock { $0 = (contexts, arguments.string) }
        return arguments.string.contains(#""keep":true"#) ? 1 : 0
    }
    type.destroy = { ctx in NodeTypeRecord.from(ctx).destroys.withLock { $0.append("type") } }
    return type
}

/// A node, without its descriptor, whose `destroy` records in its ctx, a `NodeTypeRecord`. Its runtime interface, a
/// FlowMetal4Node, reads as a FlowMetal4Sampler too, of the same layout, for a descriptor with "isSampler".
private nonisolated(unsafe) let recorderNode: FlowDisplayNode = {
    var metal4 = FlowMetal4Node.empty()
    metal4.prepare = { _, _, _ in FLOW_OK }
    metal4.encode = { _, _, _ in }
    let interface = UnsafeMutablePointer<FlowMetal4Node>.allocate(capacity: 1)
    interface.initialize(to: metal4)
    var node = FlowDisplayNode.empty()
    node.runtime = persistentStr(FLOW_RUNTIME_METAL4)
    node.configure = { _, _, _, _, _ in FLOW_OK }
    node.runtime_interface = UnsafeRawPointer(interface)
    node.destroy = { ctx in NodeTypeRecord.from(ctx).destroys.withLock { $0.append("node") } }
    return node
}()

/// `register_node_type`, `FlowNodeSink`, and `update` of a registry the module `com.example.synthetic` activated with, for
/// a type made in Swift: its `make` adds a node of the argument `descriptor` (by default at `main`) under each id of the
/// argument `ids`, then fails with `fail`; its `update` keeps the nodes with `keep`.
@MainActor
struct NativeNodeTypeTests {
    let registrar = RecordingComponentRegistrar()
    let record = NodeTypeRecord()

    private func makeRegistry(capabilities: Set<String> = NativeHost.capabilities) -> NativeRegistry {
        let registry = NativeRegistry(
            moduleID: "com.example.synthetic", capabilities: capabilities, uses: NativeHost.capabilities,
            lifetime: .passRetained(ModuleLifetime()), releases: MainThreadRelease()
        )
        registry.registry = registrar
        return registry
    }

    private func type(title: String = "Recorder", graph: Int32 = FLOW_NODE_GRAPH_DISPLAY, parameters: String = "") -> FlowNodeType {
        recorderType(ctx: record.ctx, title: title, graph: graph, parameters: parameters)
    }

    private func register(_ type: FlowNodeType, id: String = "com.example.synthetic.recorder",
                          with registry: NativeRegistry) -> (code: Int32, message: String) {
        var type = type
        var info = FlowComponentInfo.empty()
        return withFlowStr(id) { id in
            info.id = id
            return withModuleError { registry.vtable.pointee.register_node_type(registry.vtable.pointee.ctx, &info, &type, $0) }
        }
    }

    private func registeredType() throws -> NativeNodeType {
        try #require(registrar.nodeTypes.first as? NativeNodeType)
    }

    /// Releases on the main thread's run loop, as Flow's display nodes are.
    private func waitForDestroys(_ count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while record.destroys.withLock({ $0.count }) < count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func registersADisplayTypeWithItsParameters() throws {
        let parameters = #"""
        [{"name": "passes", "title": "Passes", "kind": "integer", "minimum": 1, "maximum": 3, "default": 1},
         {"name": "gain", "title": "Gain", "kind": "number", "minimum": -0.5, "maximum": 2.5, "default": 0.25},
         {"name": "on", "title": "On", "kind": "boolean", "default": true},
         {"name": "label", "title": "Label", "kind": "choice", "choices": ["a", "b"], "default": "a"}]
        """#
        #expect(register(type(parameters: parameters), with: makeRegistry()).code == FLOW_OK)
        let type = try registeredType()
        #expect(type.id == "com.example.synthetic.recorder")
        #expect(String(localized: type.title) == "Recorder")
        #expect(type.graph == .display && type.runtime == RuntimeID(FLOW_RUNTIME_METAL4))
        #expect(type.parameters.map(\.name) == ["passes", "gain", "on", "label"])
        #expect(type.parameters.map(\.kind) == [.number(1...3, isInteger: true), .number(-0.5...2.5, isInteger: false), .bool, .choice(["a", "b"])])
        #expect(type.parameters.map(\.defaultValue) == [.int(1), .double(0.25), .bool(true), .string("a")])
        #expect(type.parameters.map { String(localized: $0.title) } == ["Passes", "Gain", "On", "Label"])
    }

    /// The module keeps a type Flow refused: Flow does not destroy it.
    @Test(arguments: [
        (FLOW_NODE_GRAPH_FRAME, "R", "", FLOW_ERROR_INCOMPATIBLE, "Flow lacks Frame Graph node types"),
        (7, "R", "", FLOW_ERROR_FAILED, "graph 7"),
        (FLOW_NODE_GRAPH_DISPLAY, "", "", FLOW_ERROR_FAILED, "no title"),
        (FLOW_NODE_GRAPH_DISPLAY, "R", "{}", FLOW_ERROR_FAILED, "parameters: not a JSON array"),
        (
            FLOW_NODE_GRAPH_DISPLAY, "R", #"[{"name": "x", "title": "X", "kind": "file"}]"#, FLOW_ERROR_FAILED,
            "parameter x: kind file is not accepted: entries of a module's type hold no files"
        ),
        (
            FLOW_NODE_GRAPH_DISPLAY, "R",
            #"[{"name": "x", "title": "X", "kind": "boolean", "default": true}, {"name": "x", "title": "X", "kind": "boolean", "default": true}]"#,
            FLOW_ERROR_FAILED, "Node type com.example.synthetic.recorder has parameters of the same name"
        ),
        (
            FLOW_NODE_GRAPH_DISPLAY, "R", #"[{"name": "x", "title": "X", "kind": "integer", "minimum": 0, "maximum": 1e300, "default": 0}]"#,
            FLOW_ERROR_FAILED, "Range of com.example.synthetic.recorder.x is not finite or not within Int"
        ),
        (
            FLOW_NODE_GRAPH_DISPLAY, "R", #"[{"name": "x", "title": "X", "kind": "choice", "choices": ["a"], "default": "b"}]"#,
            FLOW_ERROR_FAILED, "Default of com.example.synthetic.recorder.x does not normalize to itself"
        ),
    ])
    func refusesWhatEntriesCannotHold(_ graph: Int32, _ title: String, _ parameters: String, _ code: Int32, _ message: String) {
        let result = register(type(title: title, graph: graph, parameters: parameters), with: makeRegistry())
        #expect(result.code == code)
        #expect(result.message == message)
        #expect(registrar.nodeTypes.isEmpty)
        #expect(record.destroys.withLock { $0 }.isEmpty)
    }

    @Test func refusesATypeWithoutMake() {
        var type = type()
        type.make = nil
        let result = register(type, with: makeRegistry())
        #expect(result.code == FLOW_ERROR_FAILED && result.message == "FlowNodeType.make is NULL")
    }

    @Test func needsNodeTypeCapability() {
        let result = register(type(), with: makeRegistry(capabilities: NativeHost.capabilities.subtracting([FLOW_CAP_NODE_TYPE])))
        #expect(result.code == FLOW_ERROR_INCOMPATIBLE && result.message == "Flow lacks node.type")
    }

    @Test func refusesIDsOutsideTheModule() {
        let result = register(type(), id: "com.example.other.recorder", with: makeRegistry())
        #expect(result.code == FLOW_ERROR_FAILED)
    }

    @Test func makeWrapsEachNodeAdded() async throws {
        _ = register(type(), with: makeRegistry())
        let type = try registeredType()
        let id = "com.example.synthetic.pass"
        let nodes = try await Task.detached { try type.make(["ids": .array([.string(id), .string(id)])]) }.value
        #expect(nodes.map(\.descriptor.id) == [id, id])
        #expect(nodes.allSatisfy { $0 is NativeMetal4ShaderNode && $0.descriptor.placement == .display(.main) })
        #expect(nodes[0] !== nodes[1])
    }

    /// The nodes of a failed `make` are released, and every node before its type.
    @Test func failedMakeReleasesItsNodes() async throws {
        _ = register(type(), with: makeRegistry())
        var type: NativeNodeType? = try registeredType()
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_FAILED, message: "")) {
            try type?.make(["ids": .array([.string("com.example.synthetic.a")]), "fail": .bool(true)])
        }
        try await waitForDestroys(1)
        #expect(record.destroys.withLock { $0 } == ["node"])
        var kept = try type?.make(["ids": .array([.string("com.example.synthetic.b")])])
        try registrar.unregister(#require(type))
        type = nil
        #expect(kept?.count == 1)
        #expect(record.destroys.withLock { $0 } == ["node"], "The node holds its type")
        kept = nil
        try await waitForDestroys(3)
        #expect(record.destroys.withLock { $0 } == ["node", "node", "type"])
    }

    @Test(arguments: [
        (
            "com.example.other.a",
            FLOW_ERROR_FAILED,
            #"component id "com.example.other.a" must start with "com.example.synthetic." (the manifest's id and a dot)"#
        ),
        (
            "com.example.synthetic.",
            FLOW_ERROR_FAILED,
            #"component id "com.example.synthetic." must start with "com.example.synthetic." (the manifest's id and a dot)"#
        ),
    ])
    func sinkRefusesIDsOutsideTheModule(_ id: String, _ code: Int32, _ message: String) {
        _ = register(type(), with: makeRegistry())
        #expect(throws: NativeModuleError.failed(code: code, message: message)) { try registeredType().make(["ids": .array([.string(id)])]) }
    }

    /// The module keeps a node Flow refused: Flow does not destroy it.
    @Test func sinkRefusesANodeItCannotRun() {
        _ = register(type(), with: makeRegistry())
        let arguments: [String: PropertyValue] = ["ids": .array([.string("com.example.synthetic.a")]), "descriptor": .string(#"{"hook": "nowhere"}"#)]
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_FAILED, message: "descriptor: unknown hook nowhere")) {
            try registeredType().make(arguments)
        }
        #expect(record.destroys.withLock { $0 }.isEmpty)
    }

    @Test(arguments: [FLOW_CAP_DISPLAY_NODE, FLOW_CAP_DISPLAY_NODE_METAL4])
    func sinkNeedsTheCapabilitiesOfNodes(_ capability: String) {
        _ = register(type(), with: makeRegistry(capabilities: NativeHost.capabilities.subtracting([capability])))
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_INCOMPATIBLE, message: "Flow lacks \(capability)")) {
            try registeredType().make(["ids": .array([.string("com.example.synthetic.a")])])
        }
    }

    /// A sampler's function is the module's for its id and the arguments of its entry: entries of other arguments key
    /// other pipelines.
    @Test func samplersKeyTheirFunctionByTheirEntry() throws {
        _ = register(type(), with: makeRegistry())
        let type = try registeredType()
        let id = "com.example.synthetic.sampler"
        let descriptor = PropertyValue.string(#"{"hook": "scaled", "isSampler": true}"#)
        let keys = try ["a", "b", "a"].map { label in
            let nodes = try type.make(["ids": .array([.string(id)]), "descriptor": descriptor, "label": .string(label)])
            return try #require(nodes.first as? NativeMetal4SamplerNode).functionKey
        }
        #expect(keys[0] == keys[2] && keys[0] != keys[1])
        let arguments = #"{"descriptor":"{\"hook\": \"scaled\", \"isSampler\": true}","ids":["com.example.synthetic.sampler"],"label":"a"}"#
        #expect(keys[0] == "external/com.example.synthetic.sampler/\(arguments)")
    }

    @Test func sinkNeedsTheSamplerCapabilityForSamplers() {
        _ = register(type(), with: makeRegistry(capabilities: NativeHost.capabilities.subtracting([FLOW_CAP_DISPLAY_SAMPLER_METAL4])))
        let arguments: [String: PropertyValue] = [
            "ids": .array([.string("com.example.synthetic.a")]), "descriptor": .string(#"{"hook": "scaled", "isSampler": true}"#),
        ]
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_INCOMPATIBLE, message: "Flow lacks display.sampler.metal4")) {
            try registeredType().make(arguments)
        }
        #expect(throws: Never.self) { try registeredType().make(["ids": .array([.string("com.example.synthetic.a")])]) }
    }

    @Test func updatePassesTheNodesAndArguments() throws {
        _ = register(type(), with: makeRegistry())
        let type = try registeredType()
        let nodes = try type.make(["ids": .array([.string("com.example.synthetic.a"), .string("com.example.synthetic.b")])])
        #expect(type.update(nodes, with: ["keep": .bool(true)]))
        let address = UInt(bitPattern: record.ctx)
        #expect(record.updated.withLock { $0?.contexts } == [address, address])
        #expect(record.updated.withLock { $0?.arguments } == #"{"keep":true}"#)
        #expect(!type.update(nodes, with: ["keep": .bool(false)]))
    }

    @Test func updateWithoutTheFunctionMakesAgain() throws {
        var flow = type()
        flow.update = nil
        _ = register(flow, with: makeRegistry())
        #expect(try !registeredType().update([], with: [:]))
    }
}
