import Darwin
import FlowModuleSDK
import FlowModuleSDKTesting
import Foundation
import Metal
import Synchronization
import Testing

/// Registers nothing in `activate` and keeps its registry, for tests to register through.
final class NodeTypeModule: FlowModule {
    @MainActor static var registry: ComponentRegistry?

    init(host: ModuleHost) {}

    func activate(_ components: ComponentRegistry) throws {
        Self.registry = components
    }
}

/// Records where `make` ran with which arguments, and what its node's `configure` got.
final class RecordingType: NodeType, @unchecked Sendable {
    // @unchecked Sendable: `parameters` is immutable; the records are Mutexes.
    let id = "com.example.sample.recording"
    var title: String { "Recording" }
    let parameters: [NodeParameter]
    let made = Mutex<(onMain: Bool, arguments: [String: PropertyValue])?>(nil)
    let configured = Mutex<[String: PropertyValue]?>(nil)

    init(parameters: [NodeParameter] = [
        NodeParameter(name: "gain", title: "Gain", kind: .number(0...2, isInteger: false), defaultValue: .double(1)),
    ]) {
        self.parameters = parameters
    }

    func make(_ arguments: [String: PropertyValue]) throws -> [any Metal4ShaderNode] {
        made.withLock { $0 = (pthread_main_np() != 0, arguments) }
        return [Node(id: id, type: self)]
    }

    final class Node: Metal4ShaderNode, @unchecked Sendable {
        // @unchecked Sendable: immutable.
        let descriptor: NodeDescriptor
        let type: RecordingType

        init(id: String, type: RecordingType) {
            descriptor = NodeDescriptor(id: id, hook: .main)
            self.type = type
        }

        func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
            type.configured.withLock { $0 = context.arguments }
            return NodeTextures(output: input)
        }

        func prepare(device: any MTLDevice) throws {}
        func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) {}
    }
}

private let passes = NodeParameter(name: "passes", title: "Passes", kind: .number(1...3, isInteger: true), defaultValue: .int(1))

@MainActor
struct NodeTypeTests {
    @Test(arguments: [
        [passes, NodeParameter(name: "label", title: "Label", kind: .choice(["a", "b"]), defaultValue: .string("a"))],
        [NodeParameter(name: "on", title: "On", kind: .bool, defaultValue: .bool(true))],
        [NodeParameter(name: "gain", title: "Gain", kind: .number(-0.5...2.5, isInteger: false), defaultValue: .double(0.25))],
        [],
    ])
    func parametersReadAsWritten(_ parameters: [NodeParameter]) throws {
        #expect(try NodeParameter.parameters(json: parameters.abiJSON) == parameters)
    }

    /// Flow's checks and messages, which FlowExternalTests check of Flow.
    @Test(arguments: [
        ("{}", "parameters: not a JSON array"),
        ("[1]", "parameters: 0 is not an object"),
        (#"[{"title": "X"}]"#, "parameter 0: no name"),
        (#"[{"name": "x"}]"#, "parameter x: no title"),
        (#"[{"name": "x", "title": "X"}]"#, "parameter x: no kind"),
        (#"[{"name": "x", "title": "X", "kind": "file"}]"#, "parameter x: kind file is not accepted: entries of a module's type hold no files"),
        (#"[{"name": "x", "title": "X", "kind": "time"}]"#, "parameter x: unknown kind time"),
        (#"[{"name": "x", "title": "X", "kind": "boolean", "default": 1}]"#, "parameter x: default is not a boolean"),
        (#"[{"name": "x", "title": "X", "kind": "integer", "default": 0.5}]"#, "parameter x: default is not an integer"),
        (#"[{"name": "x", "title": "X", "kind": "integer", "default": 0, "minimum": 0}]"#, "parameter x: no minimum or maximum"),
        (#"[{"name": "x", "title": "X", "kind": "number", "default": 0, "minimum": 2, "maximum": 1}]"#, "parameter x: minimum is above maximum"),
        (#"[{"name": "x", "title": "X", "kind": "choice", "default": "a", "choices": []}]"#, "parameter x: no choices"),
        (#"[{"name": "x", "title": "X", "kind": "choice", "choices": ["a"]}]"#, "parameter x: default is not a string"),
    ])
    func parametersFailAsInFlow(_ json: String, _ message: String) {
        #expect(throws: ModuleError(.failed, message)) { try NodeParameter.parameters(json: json) }
    }

    @Test(arguments: [
        ([passes, passes], "Node type com.example.sample.recording has parameters of the same name"),
        (
            [NodeParameter(name: "bypass", title: "Bypass", kind: .bool, defaultValue: .bool(false))],
            "Node type com.example.sample.recording has a parameter named type or bypass"
        ),
        (
            [NodeParameter(name: "x", title: "X", kind: .number(0 ... .infinity, isInteger: false), defaultValue: .double(0))],
            "parameter x: no minimum or maximum"
        ),
        (
            [NodeParameter(name: "x", title: "X", kind: .number(0...1e300, isInteger: true), defaultValue: .int(0))],
            "Range of com.example.sample.recording.x is not finite or not within Int"
        ),
        (
            [NodeParameter(name: "x", title: "X", kind: .choice(["a"]), defaultValue: .string("b"))],
            "Default of com.example.sample.recording.x does not normalize to itself"
        ),
    ])
    func registrationRefusesWhatFlowRefuses(_ parameters: [NodeParameter], _ message: String) throws {
        let host = try TestHost(NodeTypeModule.self)
        try host.activate()
        let registry = try #require(NodeTypeModule.registry)
        #expect(throws: ModuleError(.failed, message)) { try registry.register(RecordingType(parameters: parameters)) }
        #expect(host.nodeTypes.isEmpty)
    }

    @Test func registersUntilDeactivated() throws {
        let host = try TestHost(NodeTypeModule.self)
        try host.activate()
        let registry = try #require(NodeTypeModule.registry)
        try registry.register(RecordingType())
        let type = try #require(host.nodeType("recording"))
        #expect(type.title == "Recording")
        #expect(type.parameters == RecordingType().parameters)
        #expect(throws: ModuleError(.duplicate, "com.example.sample.recording is registered")) { try registry.register(RecordingType()) }
        host.deactivate()
        #expect(host.nodeTypes.isEmpty)
        #expect(throws: ModuleError(.revoked, "the module is deactivated")) { try registry.register(RecordingType()) }
    }

    @Test func needsFlowsCapability() throws {
        let host = try TestHost(NodeTypeModule.self, capabilities: Capability.all.subtracting([.nodeType]))
        try host.activate()
        let registry = try #require(NodeTypeModule.registry)
        #expect(throws: ModuleError(.incompatible, "Flow lacks node.type")) { try registry.register(RecordingType()) }
    }

    /// `make` runs off the main thread with normalized arguments, which its nodes' `configure` receives; a whole number
    /// of a `number` parameter stays `.double`, though JSON writes 2.0 as 2.
    @Test func makesOffTheMainThreadWithNormalizedArguments() throws {
        let host = try TestHost(NodeTypeModule.self)
        try host.activate()
        let type = RecordingType()
        try #require(NodeTypeModule.registry).register(type)
        let nodes = try #require(host.nodeType("recording")).make(["gain": .int(5), "other": .bool(true)])
        #expect(type.made.withLock { $0?.onMain } == false)
        #expect(type.made.withLock { $0?.arguments } == ["gain": .double(2)])
        #expect(nodes.map(\.id) == ["com.example.sample.recording"])
        #expect(nodes.first?.arguments == ["gain": .double(2)])
        let spec = NodeSpec(size: PixelSize(width: 4, height: 4), pixelFormat: .rgba16Float)
        _ = try nodes.first?.configure(input: spec, context: NodeContext(hook: .main, scaledSize: spec.size, arguments: ["gain": .double(2)]))
        #expect(type.configured.withLock { $0 } == ["gain": .double(2)])
    }

    /// The nodes of an entry need the capabilities of nodes.
    @Test func nodesNeedTheirCapabilities() throws {
        let host = try TestHost(NodeTypeModule.self, capabilities: Capability.all.subtracting([.displayNodeMetal4]))
        try host.activate()
        try #require(NodeTypeModule.registry).register(RecordingType())
        #expect(throws: ModuleError(.incompatible, "Flow lacks display.node.metal4")) { try host.nodeType("recording")?.make() }
    }

    /// SPEC.md's `inversion`: `passes` invert nodes, kept by `update` while `passes` stays.
    @Test func sampleInversionMakesAndUpdates() throws {
        let host = try TestHost(SampleModule.self)
        try host.activate()
        let type = try #require(host.nodeType("inversion"))
        #expect(type.title == "Inversion")
        let nodes = try type.make(["passes": .int(2)])
        #expect(nodes.map(\.id) == ["com.example.sample.inversion", "com.example.sample.inversion"])
        #expect(host.logs.contains(TestHost.LogEntry(.info, "inversion_passes 2")))
        #expect(type.update(nodes, with: ["passes": .int(2), "label": .string("b")]))
        #expect(nodes.first?.arguments == ["passes": .int(2), "label": .string("b")])
        #expect(!type.update(nodes, with: ["passes": .int(3)]))
        #expect(host.logs.filter { $0.message == "inversion_update" }.count == 2)
    }

    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func sampleInversionRendersAsInvert() throws {
        let resources = try SampleResources()
        let host = try TestHost(SampleModule.self, resources: resources.directory)
        try host.activate()
        let node = try #require(host.nodeType("inversion")?.make().first)
        let output = try node.render(TestImage(width: 2, height: 1, pixels: [SIMD4(0.25, 0.5, 1, 1), SIMD4(0, 0, 0, 0)]))
        #expect(output == TestImage(width: 2, height: 1, pixels: [SIMD4(0.75, 0.5, 0, 1), SIMD4(1, 1, 1, 0)]))
    }
}
