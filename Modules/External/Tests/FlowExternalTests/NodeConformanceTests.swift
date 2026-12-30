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

    /// The output `scale` and the hooks after it leave a node: the plan leaves out one of another size or offset
    /// (docs/architecture/rendering.md#hook-points). One that saves its output, such as probe, may write any.
    @Test(.requiresMetal4, arguments: [
        ("main", ["TEST_INVERT_SCALED"], nil), ("main", ["TEST_INVERT_OFFSET"], nil),
        ("scale", ["TEST_INVERT_SCALED"], nil), ("scale", [], "64 × 64 at scale, not scaledSize, 128 × 128"),
        ("scaled", [], nil), ("scaled", ["TEST_INVERT_SCALED"], "128 × 128 at scaled, not its input's 64 × 64"),
        ("output", ["TEST_INVERT_OFFSET"], "an offset at output"),
    ])
    func checksTheOutputFromScaleOn(hook: String, defines: [String], failure: String?) async throws {
        let fixture = try await TestModule(defines: ["TEST_NODE", "TEST_INVERT_ONLY", #"TEST_INVERT_HOOK="\#(hook)""#] + defines)
        let failure = failure.map { Outcome.failed("step 2 (prepare): com.example.synthetic.invert: configure returned \($0)") }
        #expect(try await ScenarioRunner(bundle: fixture.bundle.url).run(scenario("nodes")) == failure ?? .passed)
    }

    /// A node gets the arguments of its entry, as in Flow, with each of its type's choices, and after an update the new.
    @Test(.requiresMetal4) func configuresWithTheArgumentsOfItsEntry() async throws {
        let fixture = try await TestModule(defines: ["TEST_NODE", "TEST_NO_BROKEN", "TEST_LABEL_CHECKED"])
        let runner = ScenarioRunner(bundle: fixture.bundle.url)
        #expect(try await runner.run(scenario("nodes")) == .passed)
        #expect(try await runner.run(scenario("encode")) == .passed)
        let render = #""do": "render", "node": "inversion", "input": [0.25, 0.5, 0.75, 1]"#
        let made = try scenario(steps: """
        {"do": "activate"}, {"do": "make", "type": "inversion", "arguments": {"label": "b"}}, {\(render), "output": [0.75, 0.5, 0.25, 1]},
        {"do": "update", "arguments": {"label": "a"}, "result": 1}, {\(render), "error": "output size 0 × 4"}
        """)
        #expect(await runner.run(made) == .passed)
    }

    /// A module of samplers uses `display.sampler.metal4`, not `display.node.metal4`, and is checked all the same.
    @Test(.requiresMetal4, arguments: [
        ("nodes", [], nil), ("encode", [], nil),
        ("nodes", ["TEST_SAMPLER_NO_FUNCTION"], "step 2 (prepare)"), ("encode", ["TEST_SAMPLER_NO_FUNCTION"], "step 2 (encode)"),
    ])
    func checksAModuleOfSamplersOnly(name: String, defines: [String], step: String?) async throws {
        let fixture = try await TestModule(defines: ["TEST_NODE", "TEST_SAMPLER_ONLY"] + defines)
        let failure = step.map { step in
            Outcome.failed("\(step): com.example.synthetic.sampler: prepare failed: the library has no function flow_no_such_sample (failed)")
        }
        #expect(try await ScenarioRunner(bundle: fixture.bundle.url).run(scenario(name)) == failure ?? .passed)
    }

    /// Each binding of a node is of its input's spec.
    @Test(.requiresMetal4) func configuresWithTheBindings() async throws {
        let fixture = try await TestModule(defines: ["TEST_NODE", "TEST_NO_BROKEN"])
        let spec = #"{"height":64,"offset":{"x":0,"y":0},"pixelFormat":2,"width":64}"#
        let context = """
        {"arguments":{},"bindings":{"MAIN":\(spec),"NATIVE":\(spec)},"hook":"scaled",\
        "nativeSize":{"height":64,"width":64},"properties":{},"scaledSize":{"height":128,"width":128},"sourcePeak":null,"targetPeak":null}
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
        #expect(try await ScenarioRunner(bundle: fixture.bundle.url).run(scenario("nodes")) == failure.map { .failed($0) } ?? .passed)
    }

    /// `frame-encode` runs enough frames for a node that Flow gives only outputs between two: 4 at 24 fps are 8 outputs of
    /// frame-blend, of which the 4 at an input frame's time and the last are input frames.
    @Test(.requiresMetal4) func encodesAnInterpolator() async throws {
        let fixture = try await TestModule(defines: ["TEST_NODE"])
        let scenario = try scenario(steps: """
        {"do": "activate"},
        {"do": "encodeFrameNodes", "counters": {"frame_invert_encode": 4, "frame_blend_encode": 3, "frame_blend_position": 500}}
        """)
        #expect(await ScenarioRunner(bundle: fixture.bundle.url).run(scenario) == .passed)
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

    /// The built-in scenario `name`.
    private func scenario(_ name: String) throws -> Scenario {
        try #require(Scenario.all().first { $0.name == name }).scenario
    }

    /// A scenario of `steps`, JSON objects.
    private func scenario(steps: String) throws -> Scenario {
        try JSONDecoder().decode(Scenario.self, from: Data(#"{"summary": "", "steps": [\#(steps)]}"#.utf8))
    }
}
