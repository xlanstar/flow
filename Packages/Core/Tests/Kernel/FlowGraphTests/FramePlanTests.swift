import FlowGraph
import FlowModuleAPI
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import Synchronization
import Testing

/// A node type whose entries make `nodes`.
private struct StubNodeType: NodeType {
    let id: String
    let title: LocalizedStringResource
    let runtime = RuntimeID("mock-frame")
    let parameters: [NodeParameter] = []
    let nodes: @Sendable () -> [any RenderNode]

    init(_ id: String, nodes: @escaping @Sendable () -> [any RenderNode]) {
        self.id = id
        title = LocalizedStringResource(stringLiteral: id)
        self.nodes = nodes
    }

    func make(_ arguments: [String: PropertyValue]) throws -> [any RenderNode] {
        nodes()
    }
}

/// `FramePlan.compile`: segments in the user's order, entries left out with why, and when two plans are equal.
struct FramePlanTests {
    static let vs = MockFrameRuntime(id: "vs")
    static let metal = MockFrameRuntime(id: "metal")
    static let types: [any NodeType] = [MockNodeType("vs.script", runtime: vs.id), MockNodeType("metal.shader", runtime: metal.id)]

    static func entry(_ type: String, bypass: Bool = false) -> PropertyObject {
        ["type": .string(type), "bypass": .bool(bypass)]
    }

    static func compile(_ entries: [PropertyObject], excluded: [Int: String] = [:]) -> FramePlan {
        FramePlan.compile(entries, types: types, runtimes: [vs, metal], excluded: excluded)
    }

    /// Entry indices of each segment, and each segment's runtime.
    static func layout(_ plan: FramePlan) -> [String] {
        plan.segments.map { "\($0.runtime.id)\($0.entries)" }
    }

    @Test func consecutiveNodesOfOneRuntimeFormASegment() {
        let plan = Self.compile([
            Self.entry("vs.script"), Self.entry("vs.script"), Self.entry("metal.shader"), Self.entry("vs.script"),
        ])
        #expect(Self.layout(plan) == ["vs[0, 1]", "metal[2]", "vs[3]"])
        #expect(plan.skipped.isEmpty)
        #expect(plan.segments[0].renderNodes.map(\.descriptor.id) == ["vs.script", "vs.script"])
    }

    @Test func noEntriesIsNoFrameGraph() {
        #expect(Self.compile([]) == FramePlan())
        #expect(Self.compile([Self.entry("vs.script", bypass: true)]).segments.isEmpty)
    }

    /// Leaving out an entry is removing it from the list, so the nodes around it merge.
    @Test func skippedEntriesLetNeighborsMerge() {
        let plan = Self.compile(
            [
                Self.entry("vs.script"), Self.entry("metal.shader", bypass: true), Self.entry("gone.type"),
                Self.entry("metal.shader"), Self.entry("vs.script"),
            ],
            excluded: [3: "segment failed"]
        )
        #expect(Self.layout(plan) == ["vs[0, 4]"])
        #expect(plan.skipped == [
            .init(entry: 1, reason: "bypassed"),
            .init(entry: 2, reason: "no node type gone.type"),
            .init(entry: 3, reason: "segment failed"),
        ])
    }

    @Test func aTypeThatCannotMakeNodesIsSkipped() {
        let types: [any NodeType] = [MockNodeType("broken", failsToMake: true), StubNodeType("empty") { [] }]
        let plan = FramePlan.compile([Self.entry("broken"), Self.entry("empty")], types: types, runtimes: [MockFrameRuntime()])
        #expect(plan.segments.isEmpty)
        #expect(plan.skipped == [.init(entry: 0, reason: "broken cannot make nodes"), .init(entry: 1, reason: "empty made no nodes")])
    }

    /// An entry of a Display Graph type is left out without `make`.
    @Test func displayNodeTypesAreSkipped() {
        let types: [any NodeType] = [MockNodeType("shader", graph: .display, failsToMake: true)]
        let plan = FramePlan.compile([Self.entry("shader")], types: types, runtimes: [MockFrameRuntime()])
        #expect(plan.segments.isEmpty)
        #expect(plan.skipped == [.init(entry: 0, reason: "display node type in the Frame list")])
    }

    /// The Frame Graph takes only nodes placed `.frame` whose runtime is a `FrameRuntime`; the entry's other nodes stay.
    @Test func nodesTheFrameGraphCannotRunAreSkipped() {
        let type = StubNodeType("mixed") {
            [
                MockFilterNode("kept"),
                StubNode("shader", placement: .display(.main), runtime: RuntimeID("mock-frame")),
                MockFilterNode("elsewhere", runtime: RuntimeID("metal4")),
            ]
        }
        let plan = FramePlan.compile([Self.entry("mixed")], types: [type], runtimes: [MockFrameRuntime()])
        #expect(plan.segments.map { $0.renderNodes.map(\.descriptor.id) } == [["kept"]])
        #expect(plan.skipped == [
            .init(entry: 0, reason: "shader is placed in the Display Graph"),
            .init(entry: 0, reason: "elsewhere runs on metal4, not a Frame Graph runtime"),
        ])
    }

    /// `make` gets each parameter, a missing one at its default, and nothing else of the entry.
    @Test func makeGetsTheParameters() throws {
        let strength = NodeParameter(name: "strength", title: "Strength", kind: .number(0...10, isInteger: false), defaultValue: .double(1))
        let mode = NodeParameter(name: "mode", title: "Mode", kind: .choice(["fast", "slow"]), defaultValue: .string("fast"))
        let type = MockNodeType("filter", parameters: [strength, mode])
        let entry: PropertyObject = ["type": .string("filter"), "bypass": .bool(false), "strength": .double(3), "extra": .string("kept in the list")]
        let plan = FramePlan.compile([entry], types: [type], runtimes: [MockFrameRuntime()])
        let node = try #require(plan.segments.first?.nodes.first)
        let expected: [String: PropertyValue] = ["strength": .double(3), "mode": .string("fast")]
        #expect(node.arguments == expected)
        #expect((node.node as? MockFilterNode)?.arguments == expected)
    }

    @Test func requirementsComeFromTheSegmentsNodes() {
        let runtime = MockFrameRuntime(requirements: SegmentRequirements(pixelFormats: [.yuv420p], heldInputFrames: 3))
        let plan = FramePlan.compile([Self.entry("a"), Self.entry("b")], types: [MockNodeType("a"), MockNodeType("b")], runtimes: [runtime])
        #expect(plan.segments.map(\.requirements) == [SegmentRequirements(pixelFormats: [.yuv420p], heldInputFrames: 3)])
        #expect(runtime.requirementQueries.withLock { $0.map { $0.map(\.descriptor.id) } } == [["a", "b"]])
    }

    /// Each compile makes new nodes; plans are equal when made from the same entries for the same runtimes.
    @Test func plansCompareByWhatMadeThem() {
        let entries = [Self.entry("vs.script"), Self.entry("metal.shader")]
        #expect(Self.compile(entries) == Self.compile(entries))
        #expect(Self.compile(entries) != Self.compile([Self.entry("metal.shader"), Self.entry("vs.script")]))
        #expect(Self.compile(entries) != Self.compile([entries[0], Self.entry("metal.shader", bypass: true)]))
        #expect(Self.compile(entries) != Self.compile(entries, excluded: [1: "failed"]))
        let reregistered = FramePlan.compile(entries, types: Self.types, runtimes: [Self.vs, MockFrameRuntime(id: "metal")])
        #expect(Self.compile(entries) != reregistered)

        let strength = NodeParameter(name: "strength", title: "Strength", kind: .number(0...10, isInteger: false), defaultValue: .double(1))
        let types: [any NodeType] = [MockNodeType("filter", parameters: [strength])]
        let runtimes = [MockFrameRuntime()]
        let weak = FramePlan.compile([["type": .string("filter"), "strength": .double(1)]], types: types, runtimes: runtimes)
        let strong = FramePlan.compile([["type": .string("filter"), "strength": .double(2)]], types: types, runtimes: runtimes)
        #expect(weak != strong)
    }

    // MARK: Format negotiation

    static let display: Set<VideoPixelFormat> = [.nv12, .p010]

    @Test func theDecoderNegotiatesWithTheFirstSegment() {
        let first = MockFrameRuntime(id: "first", requirements: SegmentRequirements(pixelFormats: [.yuv420p, .nv12], heldInputFrames: 0))
        let types: [any NodeType] = [MockNodeType("a", runtime: first.id)]
        let plan = FramePlan.compile([Self.entry("a")], types: types, runtimes: [first])
        #expect(plan.decoderFormats(display: Self.display) == [.yuv420p, .nv12])
        #expect(FramePlan().decoderFormats(display: Self.display) == Self.display)
    }

    /// A segment's output must be what the next segment takes, the last one's what the display takes.
    @Test func eachOutputMustFitWhatFollows() {
        let first = MockFrameRuntime(id: "first", requirements: SegmentRequirements(pixelFormats: [.nv12], heldInputFrames: 0))
        let second = MockFrameRuntime(id: "second", requirements: SegmentRequirements(pixelFormats: [.yuv420p], heldInputFrames: 0))
        let types: [any NodeType] = [MockNodeType("a", runtime: first.id), MockNodeType("b", runtime: second.id)]
        let plan = FramePlan.compile([Self.entry("a"), Self.entry("b")], types: types, runtimes: [first, second])
        #expect(plan.outputFormats(ofSegment: 0, display: Self.display) == [.yuv420p])
        #expect(plan.outputFormats(ofSegment: 1, display: Self.display) == Self.display)
        #expect(plan.outputProblem(ofSegment: 0, output: .yuv420p, display: Self.display) == nil)
        #expect(plan.outputProblem(ofSegment: 0, output: .nv12, display: Self.display) == "outputs nv12, which second does not take")
        #expect(plan.outputProblem(ofSegment: 1, output: .p010, display: Self.display) == nil)
        #expect(plan.outputProblem(ofSegment: 1, output: .yuv420p, display: Self.display) == "outputs yuv420p, which the display does not take")
    }

    /// Skipping a segment for its output recompiles without its entries; neighbors of one runtime merge.
    @Test func aSkippedSegmentRecompilesWithoutItsEntries() {
        let plan = Self.compile([Self.entry("vs.script"), Self.entry("metal.shader"), Self.entry("vs.script")])
        let reason = "outputs nv12, which vs does not take"
        let excluded = Dictionary(uniqueKeysWithValues: plan.segments[1].entries.map { ($0, reason) })
        let recompiled = Self.compile([Self.entry("vs.script"), Self.entry("metal.shader"), Self.entry("vs.script")], excluded: excluded)
        #expect(Self.layout(recompiled) == ["vs[0, 2]"])
        #expect(recompiled.skipped == [.init(entry: 1, reason: reason)])
    }
}
