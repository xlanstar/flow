import FlowModuleAPI
import FlowPlayerAPI
import FlowTestSupport
import Testing

/// `RecordingComponentRegistrar` rejects and removes what the host does, so module tests catch it.
@MainActor
struct RecordingComponentRegistrarTests {
    @Test func rejectsANodeOfAnIDAlreadyRegistered() throws {
        let registrar = RecordingComponentRegistrar()
        let first = MockFilterNode("blur")
        try registrar.register(first)
        #expect(throws: RegistrationError.duplicate("blur")) { try registrar.register(MockFilterNode("blur")) }
        registrar.unregister(first)
        try registrar.register(MockFilterNode("blur"))
        #expect(registrar.renderNodes.count == 1)
    }

    @Test func unregistersNodeTypesByID() throws {
        let registrar = RecordingComponentRegistrar()
        try registrar.register(MockNodeType("a"))
        try registrar.register(MockNodeType("b"))
        registrar.unregister(MockNodeType("a"))
        #expect(registrar.nodeTypes.map(\.id) == ["b"])
    }
}
