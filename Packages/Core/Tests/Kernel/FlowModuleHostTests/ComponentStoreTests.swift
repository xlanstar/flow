import FlowComponents
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import Foundation
import Testing

private struct StubNodeType: NodeType {
    let id: String
    var title: LocalizedStringResource { LocalizedStringResource(stringLiteral: id) }
    let runtime = RuntimeID("frame")
    let parameters: [NodeParameter] = []
    func make(_ arguments: [String: PropertyValue]) throws -> [any RenderNode] { [] }
}

private final class StubFrameRuntime: FrameRuntime {
    let id = RuntimeID("frame")
    func requirements(for nodes: [any RenderNode]) -> SegmentRequirements {
        SegmentRequirements(pixelFormats: [], heldInputFrames: 0)
    }

    func makeSegment(_ nodes: [any RenderNode], input: any FrameSource, maxHeldFrames: Int) throws -> any FrameSource {
        input
    }
}

private final class StubShaderNode: ShaderNode {
    let descriptor: NodeDescriptor
    let runtime = RuntimeID("display")
    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures { NodeTextures(output: input) }
    func setQuality(_ level: Int) {}

    init(_ id: String = "stub") {
        descriptor = NodeDescriptor(id: id, placement: .display(.main))
    }
}

private final class StubNodeAndType: ShaderNode, NodeType {
    let descriptor: NodeDescriptor
    let runtime = RuntimeID("display")
    var id: String { descriptor.id }
    var title: LocalizedStringResource { LocalizedStringResource(stringLiteral: id) }
    let parameters: [NodeParameter] = []
    func make(_ arguments: [String: PropertyValue]) throws -> [any RenderNode] { [] }
    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures { NodeTextures(output: input) }
    func setQuality(_ level: Int) {}

    init(_ id: String) {
        descriptor = NodeDescriptor(id: id, placement: .display(.main))
    }
}

/// Node types, nodes, and Frame Graph runtimes register like other components (docs/architecture/modules.md#module-api).
@MainActor
struct ComponentStoreTests {
    let store = ComponentStore()

    @Test func nodeTypesAreUniqueAndRevokedWithTheirOwner() throws {
        let alpha = RegistrationOwner(id: "alpha"), beta = RegistrationOwner(id: "beta")
        store.add(alpha)
        store.add(beta)
        try store.makeRegistrar(owner: beta).register(StubNodeType(id: "blur"))
        try store.makeRegistrar(owner: alpha).register(StubNodeType(id: "script"))
        #expect(store.nodeTypes.map(\.id) == ["script", "blur"])
        #expect(store.nodeType("blur")?.id == "blur")
        #expect(throws: RegistrationError.duplicate("blur")) { try store.makeRegistrar(owner: alpha).register(StubNodeType(id: "blur")) }

        let registrar = store.makeRegistrar(owner: beta)
        store.removeAll(ownedBy: beta)
        #expect(store.nodeTypes.map(\.id) == ["script"])
        #expect(store.nodeType("blur") == nil)
        #expect(throws: RegistrationError.revoked) { try registrar.register(StubNodeType(id: "late")) }
    }

    /// A module removes its own types by id; another owner's, or after revocation, stay as they are.
    @Test func nodeTypesUnregisterById() throws {
        let alpha = RegistrationOwner(id: "alpha"), beta = RegistrationOwner(id: "beta")
        let registrar = store.makeRegistrar(owner: alpha)
        try registrar.register(StubNodeType(id: "a"))
        try registrar.register(StubNodeType(id: "b"))
        let revision = store.revision
        try store.makeRegistrar(owner: beta).unregister(StubNodeType(id: "a"))
        #expect(store.revision == revision)
        try registrar.unregister(StubNodeType(id: "a"))
        #expect(store.nodeTypes.map(\.id) == ["b"])
        #expect(store.revision == revision + 1)
        try registrar.register(StubNodeType(id: "a"))

        store.removeAll(ownedBy: alpha)
        #expect(throws: RegistrationError.revoked) { try registrar.unregister(StubNodeType(id: "a")) }
    }

    /// `render.scale` and the like choose a node by id, so ids are unique across owners until unregistered.
    @Test func nodeIDsAreUnique() throws {
        let alpha = RegistrationOwner(id: "alpha"), beta = RegistrationOwner(id: "beta")
        let first = StubShaderNode("sharpen")
        try store.makeRegistrar(owner: alpha).register(first)
        #expect(throws: RegistrationError.duplicate("sharpen")) { try store.makeRegistrar(owner: beta).register(StubShaderNode("sharpen")) }
        try store.makeRegistrar(owner: alpha).unregister(first)
        try store.makeRegistrar(owner: beta).register(StubShaderNode("sharpen"))
        #expect(store.renderNodes.count == 1)
    }

    /// A module replaces its own nodes; another owner's, or after revocation, stay as they are.
    @Test func nodesUnregisterByIdentity() throws {
        let alpha = RegistrationOwner(id: "alpha"), beta = RegistrationOwner(id: "beta")
        let first = StubShaderNode("first"), second = StubShaderNode("second")
        let registrar = store.makeRegistrar(owner: alpha)
        try registrar.register(first)
        try registrar.register(second)
        let revision = store.revision
        try store.makeRegistrar(owner: beta).unregister(first)
        #expect(store.revision == revision)
        try registrar.unregister(first)
        #expect(store.renderNodes.map(ObjectIdentifier.init) == [ObjectIdentifier(second)])
        #expect(store.revision == revision + 1)

        store.removeAll(ownedBy: alpha)
        #expect(throws: RegistrationError.revoked) { try registrar.unregister(second) }
    }

    /// One value registered both as a node and as a type: each `unregister` removes only its own kind.
    @Test func unregisterRemovesOnlyItsKind() throws {
        let registrar = store.makeRegistrar(owner: RegistrationOwner(id: "alpha"))
        let first = StubNodeAndType("first"), second = StubNodeAndType("second")
        for value in [first, second] {
            try registrar.register(value as any NodeType)
            try registrar.register(value as any RenderNode)
        }
        try registrar.unregister(first as any NodeType)
        try registrar.unregister(second as any RenderNode)
        #expect(store.renderNodes.map(\.descriptor.id) == ["first"])
        #expect(store.nodeTypes.map(\.id) == ["second"])
    }

    /// What makes a Display instance again: a type registered again is another registration.
    @Test func registrationsTellWhoAndWhen() throws {
        let alpha = RegistrationOwner(id: "alpha")
        let registrar = store.makeRegistrar(owner: alpha)
        let type = StubNodeType(id: "blur")
        try registrar.register(type)
        let first = try #require(store.registrations((any NodeType).self).first)
        #expect(first.owner == alpha && first.value.id == "blur")
        try registrar.unregister(type)
        try registrar.register(type)
        #expect(store.registrations((any NodeType).self).map(\.number) != [first.number])
    }

    @Test func frameRuntimesRegisterAsRuntimes() throws {
        try store.makeRegistrar(owner: RegistrationOwner(id: "frame")).register(StubFrameRuntime())
        #expect(store.frameRuntimes.map(\.id) == [RuntimeID("frame")])
        #expect(store.runtime(RuntimeID("frame")) is any FrameRuntime)
        #expect(store.displayRuntimes.isEmpty)
    }
}
