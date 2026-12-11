import FlowModuleAPI
import FlowPlayerAPI
import Foundation
import Testing

private struct StubNodeType: NodeType {
    let id = "blur"
    let title: LocalizedStringResource = "Blur"
    let runtime = RuntimeID("frame")
    let parameters: [NodeParameter]
    func make(_ arguments: [String: PropertyValue]) throws -> [any RenderNode] { [] }
}

/// Registries stop on parameters `render.frame-nodes` entries cannot hold.
struct NodeTypeTests {
    static let radius = NodeParameter(name: "radius", title: "Radius", kind: .number(1...8, isInteger: true), defaultValue: .int(2))

    /// A type that does not say otherwise runs in the Frame Graph and makes new nodes for changed arguments.
    @MainActor @Test func defaultsAreFrameAndNoUpdate() {
        let type = StubNodeType(parameters: [])
        #expect(type.graph == .frame)
        #expect(!type.update([], with: ["radius": .int(3)]))
    }

    @Test func validParametersHaveNoProblem() {
        let script = NodeParameter(name: "script", title: "Script", kind: .file(extensions: ["vpy"]), defaultValue: .string(""))
        #expect(StubNodeType(parameters: [Self.radius, script]).parameterProblem == nil)
    }

    @Test(arguments: [
        ([radius, radius], "Node type blur has parameters of the same name"),
        ([NodeParameter(name: "bypass", title: "Bypass", kind: .bool, defaultValue: .bool(false))], "Node type blur has a parameter named type or bypass"),
        ([NodeParameter(name: "on", title: "On", kind: .bool, defaultValue: .int(1))], "Default of blur.on does not normalize to itself"),
        (
            [NodeParameter(name: "n", title: "N", kind: .number(1...8, isInteger: true), defaultValue: .int(9))],
            "Default of blur.n does not normalize to itself"
        ),
        (
            [NodeParameter(name: "n", title: "N", kind: .number(0...Double.infinity, isInteger: false), defaultValue: .double(0))],
            "Range of blur.n is not finite or not within Int"
        ),
        (
            [NodeParameter(name: "n", title: "N", kind: .number(0...1e19, isInteger: true), defaultValue: .int(0))],
            "Range of blur.n is not finite or not within Int"
        ),
    ])
    func invalidParametersHaveAProblem(parameters: [NodeParameter], problem: String) {
        #expect(StubNodeType(parameters: parameters).parameterProblem == problem)
    }
}
