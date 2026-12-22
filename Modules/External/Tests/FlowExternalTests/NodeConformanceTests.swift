@testable import FlowModuleConformance
import FlowModuleFormat
import FlowPlayerAPI
import Foundation
import Testing

/// The conformance steps on every node of a module, `prepare` and `encode`, against SyntheticNode.m's variants.
@MainActor
struct NodeConformanceTests {
    /// A node whose `configure` throws is left out of the plan, as in Flow: `nodes` still prepares it, and `encode` has
    /// nothing to encode. An output outside the ABI, or without the picture's channels, is no such answer.
    @Test(.requiresMetal4, arguments: [
        ("prepare", "TEST_INVERT_LEFT_OUT", nil), ("encode", "TEST_INVERT_LEFT_OUT", nil),
        ("prepare", "TEST_INVERT_EMPTY_OUTPUT", "step 2 (prepare): com.example.synthetic.invert: output size 0 × 64"),
        ("encode", "TEST_INVERT_EMPTY_OUTPUT", "step 2 (encode): com.example.synthetic.invert: output size 0 × 64"),
        (
            "prepare", "TEST_INVERT_ONE_CHANNEL",
            "step 2 (prepare): com.example.synthetic.invert: configure returned r16Float, which lacks channels of the picture at main"
        ),
    ])
    func acceptsANodeLeftOut(action: String, define: String, failure: String?) async throws {
        let fixture = try await TestModule(defines: ["TEST_NODE", "TEST_INVERT_ONLY", define])
        let scenario = try scenario(steps: """
        {"do": "activate"}, {"do": "\(action)", "counters": {"invert_prepare": \(action == "prepare" ? 1 : 0), "invert_encode": 0}}
        """)
        #expect(await ScenarioRunner(bundle: fixture.bundle.url).run(scenario) == failure.map { .failed($0) } ?? .passed)
    }

    /// Each binding of a node is of its input's spec.
    @Test(.requiresMetal4) func configuresWithTheBindings() async throws {
        let fixture = try await TestModule(defines: ["TEST_NODE", "TEST_NO_BROKEN"])
        let spec = #"{"height":64,"offset":{"x":0,"y":0},"pixelFormat":2,"width":64}"#
        let context = """
        {"arguments":{},"bindings":{"MAIN":\(spec),"NATIVE":\(spec)},"hook":"scaled","properties":{},\
        "scaledSize":{"height":128,"width":128},"sourcePeak":null,"sourceSize":{"height":64,"width":64},"targetPeak":null}
        """
        let text = try String(decoding: JSONEncoder().encode(context), as: UTF8.self)
        let scenario = try scenario(steps: #"{"do": "activate"}, {"do": "prepare", "texts": {"probe_context": \#(text)}}"#)
        #expect(await ScenarioRunner(bundle: fixture.bundle.url).run(scenario) == .passed)
    }

    /// `nodes` also prepares what a node type makes with choices other than its defaults; where `make` throws, Flow leaves
    /// the entry out.
    @Test(.requiresMetal4, arguments: [
        ("TEST_LABEL_B_BREAKS", """
        step 2 (prepare): com.example.synthetic.inversion with label b: com.example.synthetic.inversion: \
        prepare failed: broken on purpose (failed)
        """),
        ("TEST_LABEL_B_FAILS", nil),
    ])
    func preparesTheNodesOfEachChoice(define: String, failure: String?) async throws {
        let fixture = try await TestModule(defines: ["TEST_NODE", "TEST_NO_BROKEN", define])
        let nodes = try #require(Scenario.all().first { $0.name == "nodes" }).scenario
        #expect(await ScenarioRunner(bundle: fixture.bundle.url).run(nodes) == failure.map { .failed($0) } ?? .passed)
    }

    /// Every combination of choices and booleans, the defaults first; over the limit, each value with the others' defaults.
    @Test func combinesTheChoices() {
        let parameters = [
            NodeParameter(name: "count", title: "", kind: .number(1...3, isInteger: true), defaultValue: .int(1)),
            NodeParameter(name: "mode", title: "", kind: .choice(["a", "b", "c"]), defaultValue: .string("b")),
            NodeParameter(name: "fast", title: "", kind: .bool, defaultValue: .bool(true)),
        ]
        let (first, last, slow) = (["mode": PropertyValue.string("a")], ["mode": PropertyValue.string("c")], ["fast": PropertyValue.bool(false)])
        #expect(choiceArguments(of: parameters) == [[:], first, last, slow, first.merging(slow) { $1 }, last.merging(slow) { $1 }])
        #expect(choiceArguments(of: parameters, limit: 5) == [[:], first, last, slow])
        #expect(choiceArguments(of: []) == [[:]])
    }

    /// A scenario of `steps`, JSON objects.
    private func scenario(steps: String) throws -> Scenario {
        try JSONDecoder().decode(Scenario.self, from: Data(#"{"summary": "", "steps": [\#(steps)]}"#.utf8))
    }
}
