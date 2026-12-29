@testable import FlowEngine
import FlowGraph
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import Synchronization
import Testing

/// `DisplayCompiler`: candidate plans in order, without the Render thread (docs/architecture/rendering.md#compilation).
@MainActor
struct DisplayCompilerTests {
    final class Client: PresenterClient {
        func vsync(_ timing: VSyncTiming) {}
        func displayTargetDidChange() {}
        func frameDidPresent(_ frame: PresentedFrame) {}
    }

    static let video = VideoFormat(codec: .h264, chromaFormat: .yuv420, chromaBitDepth: 8, size: PixelSize(width: 1920, height: 1080))
    static let target = DisplayTarget(size: PixelSize(width: 1280, height: 720), refreshRateRange: 60...60)

    static func compiler(_ runtime: MockDisplayRuntime, nodes: [any RenderNode] = []) throws -> DisplayCompiler {
        let presenter = try MockPresenterFactory().make(PresentationSurface(NSObject()), client: Client())
        return try DisplayCompiler(
            source: StreamSpec(video: video, pixelFormat: .nv12),
            nodes: nodes.map { DisplayNodes.Node($0) },
            runtime: runtime,
            connection: runtime.connect(presenter)
        )
    }

    /// The pipeline `compilation` built; `nil` for none.
    static func built(_ compilation: DisplayCompiler.Compilation) -> DisplayCompiler.PlannedPipeline? {
        if case .built(let made) = compilation { made } else { nil }
    }

    static func isUnchanged(_ compilation: DisplayCompiler.Compilation) -> Bool {
        if case .unchanged = compilation { true } else { false }
    }

    /// The candidate `compilation` asks the runtime to prepare; `nil` for none.
    static func candidate(_ compilation: DisplayCompiler.Compilation) -> DisplayGraph.Compiled? {
        if case .needsPreparation(let candidate) = compilation { candidate } else { nil }
    }

    nonisolated static func blendsOverlays(_ plan: DisplayPlan?) -> Bool {
        plan?.passes.contains { $0.overlay != nil } ?? false
    }

    static func pipelinesMade(_ runtime: MockDisplayRuntime) -> Int {
        runtime.plans.withLock { $0.count }
    }

    @Test("A new plan makes a pipeline; the same plan again makes none")
    func unchangedPlanMakesNoPipeline() throws {
        let runtime = MockDisplayRuntime()
        let compiler = try Self.compiler(runtime)
        let first = try #require(Self.built(compiler.compile(for: Self.target, overlays: false)))
        #expect(compiler.plan == first.plan)
        #expect(try Self.isUnchanged(compiler.compile(for: Self.target, overlays: false)))
        #expect(Self.pipelinesMade(runtime) == 1)

        var resized = Self.target
        resized.size = PixelSize(width: 640, height: 360)
        let second = try #require(Self.built(compiler.compile(for: resized, overlays: false)))
        #expect(second.plan.output.size == resized.size)
        #expect(compiler.plan == second.plan)
        #expect(Self.pipelinesMade(runtime) == 2)
    }

    /// docs/architecture/rendering.md#compilation: a decoder with another layout changes plans; a frame rate alone does not.
    @Test func sourceChangesPlansUnlessOnlyItsFrameRateChanged() throws {
        let runtime = MockDisplayRuntime()
        let compiler = try Self.compiler(runtime)
        _ = try #require(Self.built(compiler.compile(for: Self.target, overlays: false)))

        var retimed = compiler.source
        retimed.frameRate = FrameRate(60)
        #expect(!compiler.setSource(retimed))
        #expect(compiler.source == retimed)
        #expect(try Self.isUnchanged(compiler.compile(for: Self.target, overlays: false)))

        var tenBit = retimed
        tenBit.pixelFormat = .p010
        #expect(compiler.setSource(tenBit))
        let made = try #require(Self.built(compiler.compile(for: Self.target, overlays: false)))
        #expect(made.plan.source.pixelFormat == .p010)
        #expect(Self.pipelinesMade(runtime) == 2)
    }

    /// Before the first layout: no pipeline yet, and the overlays asked for are kept for the next compile.
    @Test func targetWithoutSizeMakesNoPipeline() throws {
        let runtime = MockDisplayRuntime()
        let compiler = try Self.compiler(runtime)
        var target = Self.target
        target.size = PixelSize(width: 0, height: 0)
        #expect(try Self.isUnchanged(compiler.compile(for: target, overlays: true)))
        #expect(compiler.plan == nil)
        #expect(compiler.overlays)
        #expect(Self.pipelinesMade(runtime) == 0)
    }

    /// docs/architecture/rendering.md#runtime-interface: a plan that needs a step the runtime lacks is rejected with why,
    /// with or without overlays, also before the target has a size, and makes no pipeline.
    @Test(arguments: [PixelSize(width: 1280, height: 720), PixelSize(width: 0, height: 0)])
    func missingRequiredStepRejectsThePlan(size: PixelSize) throws {
        let runtime = MockDisplayRuntime(supportedSteps: Set(DisplayStep.Kind.allCases).subtracting([.yuvToRGB]))
        let compiler = try Self.compiler(runtime)
        var target = Self.target
        target.size = size
        #expect(throws: DisplayGraphError.unsupportedStep(.yuvToRGB)) { try compiler.compile(for: target, overlays: true) }
        #expect(compiler.plan == nil)
        #expect(Self.pipelinesMade(runtime) == 0)
    }

    /// The plan without nodes is a candidate of its own: once the runtime took it, the same inputs make no pipeline.
    /// The rejected candidate's states go at once (docs/architecture/rendering.md#hook-points).
    @Test func rejectedNodesFallBackToThePlanWithout() throws {
        let runtime = MockDisplayRuntime(rejectsNodes: true)
        let node = MockShaderNode("sharpen")
        let compiler = try Self.compiler(runtime, nodes: [node])
        let made = try #require(Self.built(compiler.compile(for: Self.target, overlays: false)))
        #expect(made.plan.passes.count == 1)
        #expect(runtime.nodes.withLock { $0 } == [[]])
        #expect(node.configured.withLock { $0.count } == 1 && node.liveStates.load(ordering: .relaxed) == 0)
        #expect(try Self.isUnchanged(compiler.compile(for: Self.target, overlays: false)))
        #expect(Self.pipelinesMade(runtime) == 1)
    }

    /// Modules replaced their nodes: a plan like the current one runs other nodes, so it makes a pipeline once.
    @Test func newNodesMakeAPipelineForAnUnchangedPlan() throws {
        let runtime = MockDisplayRuntime()
        let compiler = try Self.compiler(runtime, nodes: [MockShaderNode("invert")])
        let first = try #require(Self.built(compiler.compile(for: Self.target, overlays: false)))
        #expect(compiler.setNodes(compiler.nodes) == .none)

        #expect(compiler.setNodes([DisplayNodes.Node(MockShaderNode("invert"))]) == .nodes)
        let made = try #require(Self.built(compiler.compile(for: Self.target, overlays: false)))
        #expect(made.plan == first.plan)
        #expect(try Self.isUnchanged(compiler.compile(for: Self.target, overlays: false)))
        #expect(Self.pipelinesMade(runtime) == 2)

        #expect(compiler.setNodes([]) == .nodes)
        #expect(try Self.built(compiler.compile(for: Self.target, overlays: false))?.plan.passes.count == 1)
    }

    /// The same nodes of other entries make no pipeline for an unchanged plan; other arguments, which the nodes'
    /// states hold, or the same plan with its nodes in another order do.
    @Test func instancesChangeThePipelineOnlyWithItsNodes() throws {
        let runtime = MockDisplayRuntime()
        let (first, second) = (MockShaderNode("shader"), MockShaderNode("shader"))
        func offer(_ node: MockShaderNode, _ entry: Int, _ arguments: [String: PropertyValue] = [:]) -> DisplayNodes.Node {
            DisplayNodes.Node(node, instance: DisplayNodes.Instance(entry: entry, type: "shader", arguments: arguments))
        }
        let compiler = try Self.compiler(runtime)
        #expect(compiler.setNodes([offer(first, 0), offer(second, 1)]) == .nodes)
        let made = try #require(Self.built(compiler.compile(for: Self.target, overlays: false)))
        #expect(compiler.setNodes([offer(first, 1), offer(second, 2)]) == .instances)
        #expect(try Self.isUnchanged(compiler.compile(for: Self.target, overlays: false)))
        #expect(compiler.nodeStatuses.map(\.position) == [.display(hook: "main", entry: 1), .display(hook: "main", entry: 2)])
        #expect(compiler.setNodes([offer(first, 1, ["x": .int(1)]), offer(second, 2)]) == .arguments)
        #expect(try Self.built(compiler.compile(for: Self.target, overlays: false))?.plan == made.plan)
        #expect(runtime.stateContexts.withLock { $0.last?.first??.arguments } == ["x": .int(1)])
        #expect(try Self.isUnchanged(compiler.compile(for: Self.target, overlays: false)))

        #expect(compiler.setNodes([offer(second, 1), offer(first, 2)]) == .nodes)
        #expect(try Self.built(compiler.compile(for: Self.target, overlays: false))?.plan == made.plan)
        #expect(Self.pipelinesMade(runtime) == 3)
    }

    /// A value a node reads makes a pipeline of its new state for an unchanged plan; the states of a compile that builds
    /// nothing go at once, so only the pipelines hold any (docs/architecture/rendering.md#hook-points).
    @Test func valuesNodesReadMakeAPipelineOfTheirStates() throws {
        let runtime = MockDisplayRuntime()
        let node = MockShaderNode("sharpen", properties: ["test.strength"])
        let compiler = try Self.compiler(runtime, nodes: [node])
        compiler.options.nodeProperties = ["test.strength": .double(0.5)]
        var pipeline = try #require(Self.built(compiler.compile(for: Self.target, overlays: false))).pipeline
        #expect(try Self.isUnchanged(compiler.compile(for: Self.target, overlays: false)))
        #expect(node.liveStates.load(ordering: .relaxed) == 1, "Only the pipeline's")

        compiler.options.nodeProperties = ["test.strength": .double(0.7)]
        let made = try #require(Self.built(compiler.compile(for: Self.target, overlays: false)))
        #expect(made.plan == compiler.plan)
        #expect(runtime.stateContexts.withLock { $0.map { $0.first??.properties } } == [
            ["test.strength": .double(0.5)], ["test.strength": .double(0.7)],
        ])
        pipeline = made.pipeline
        #expect(node.liveStates.load(ordering: .relaxed) == 1, "The old pipeline's went with it")
        withExtendedLifetime(pipeline) {}
    }

    /// A candidate waiting for preparation holds no state: the compile after it configures again.
    @Test func candidatesToPrepareHoldNoStates() throws {
        let runtime = MockDisplayRuntime(requiresPreparation: { _ in true })
        let node = MockShaderNode("invert")
        let compiler = try Self.compiler(runtime, nodes: [node])
        let candidate = try #require(Self.candidate(compiler.compile(for: Self.target, overlays: false)))
        #expect(candidate.nodes.count == 1 && candidate.states.isEmpty)
        #expect(node.liveStates.load(ordering: .relaxed) == 0)
        compiler.didPrepare(candidate.plan)
        let made = try #require(Self.built(compiler.compile(for: Self.target, overlays: false)))
        #expect(made.compiled.states.count == 1)
        #expect(node.liveStates.load(ordering: .relaxed) == 1)
    }

    /// Two instances of one type left out in another order than offered keep their own reasons (matched by identity).
    @Test func skippedInstancesKeepTheirReasons() throws {
        let runtime = MockDisplayRuntime()
        // Reads a property not set, so its `configure` throws after the bypassed one was left out.
        let (failing, bypassed) = (MockShaderNode("shader", properties: ["test.off"]), MockShaderNode("shader"))
        let compiler = try Self.compiler(runtime)
        _ = compiler.setNodes([
            DisplayNodes.Node(failing, instance: DisplayNodes.Instance(entry: 0, type: "shader", arguments: [:])),
            DisplayNodes.Node(bypassed, instance: DisplayNodes.Instance(entry: 1, type: "shader", arguments: [:], isBypassed: true)),
        ])
        _ = try compiler.compile(for: Self.target, overlays: false)
        let reasons = compiler.nodeStatuses.map(\.skippedReason)
        #expect(reasons.count == 2 && reasons[0] != nil && reasons[0] != "bypassed" && reasons[1] == "bypassed")
    }

    /// A node that saves a texture changes nothing on screen by itself.
    @Test func statusesTellNodesThatSaveATexture() throws {
        let nodes = [MockShaderNode("saver", savedTexture: DisplayTextureName(rawValue: "EDGES")), MockShaderNode("picture")]
        let compiler = try Self.compiler(MockDisplayRuntime(), nodes: nodes)
        _ = try compiler.compile(for: Self.target, overlays: false)
        #expect(compiler.nodeStatuses.map(\.savesTexture) == [true, false])
        #expect(compiler.nodeStatuses.allSatisfy { $0.pass != nil })
    }

    @Test func rejectedOverlaysFallBackWithoutAPipeline() throws {
        let runtime = MockDisplayRuntime(rejectsOverlays: true)
        let compiler = try Self.compiler(runtime)
        let made = try #require(Self.built(compiler.compile(for: Self.target, overlays: true)))
        #expect(!Self.blendsOverlays(made.plan))
        #expect(!compiler.overlays)
    }

    /// Before the first layout the overlay plan does not compile; once the target has a size, a rejected overlay plan
    /// still falls back, since nothing shows yet.
    @Test func rejectedOverlaysFallBackUntilAPipelineExists() throws {
        let runtime = MockDisplayRuntime(rejectsOverlays: true)
        let compiler = try Self.compiler(runtime)
        var unsized = Self.target
        unsized.size = PixelSize(width: 0, height: 0)
        #expect(try Self.isUnchanged(compiler.compile(for: unsized, overlays: true)))
        #expect(compiler.overlays)
        let made = try #require(Self.built(compiler.compile(for: Self.target, overlays: compiler.overlays)))
        #expect(!Self.blendsOverlays(made.plan))
        #expect(!compiler.overlays)
    }

    /// Once a pipeline exists a rejected plan changes nothing, so the current pipeline stays.
    @Test func rejectedOverlaysKeepTheCurrentPlan() throws {
        let runtime = MockDisplayRuntime(rejectsOverlays: true)
        let compiler = try Self.compiler(runtime)
        let current = try #require(Self.built(compiler.compile(for: Self.target, overlays: false))).plan
        #expect(throws: MockError.self) { try compiler.compile(for: Self.target, overlays: true) }
        #expect(compiler.plan == current)
        #expect(!compiler.overlays)
        #expect(Self.pipelinesMade(runtime) == 1)
    }

    @Test("Overlays and nodes both rejected: the last candidate, without either")
    func lastCandidateHasNeither() throws {
        let runtime = MockDisplayRuntime(rejectsOverlays: true, rejectsNodes: true)
        let compiler = try Self.compiler(runtime, nodes: [MockShaderNode("sharpen")])
        let made = try #require(Self.built(compiler.compile(for: Self.target, overlays: true)))
        #expect(!Self.blendsOverlays(made.plan))
        #expect(made.plan.passes.count == 1)
        #expect(runtime.nodes.withLock { $0 } == [[]])
        #expect(!compiler.overlays)
    }

    // MARK: Preparation (`DisplayRuntime.isPipelinePrepared`)

    /// An unprepared candidate makes no pipeline and keeps the current plan; once prepared, the same inputs build it.
    @Test func unpreparedPlanWaitsForPreparation() throws {
        let runtime = MockDisplayRuntime(requiresPreparation: { Self.blendsOverlays($0) })
        let compiler = try Self.compiler(runtime)
        let current = try #require(Self.built(compiler.compile(for: Self.target, overlays: false))).plan
        let candidate = try #require(Self.candidate(compiler.compile(for: Self.target, overlays: true)))
        #expect(Self.blendsOverlays(candidate.plan))
        #expect(compiler.plan == current)
        #expect(compiler.overlays, "Recompiles meanwhile (resizes) keep asking for overlays")
        #expect(Self.pipelinesMade(runtime) == 1)

        compiler.didPrepare(candidate.plan)
        let made = try #require(Self.built(compiler.compile(for: Self.target, overlays: compiler.overlays)))
        #expect(made.plan == candidate.plan)
        #expect(compiler.plan == candidate.plan)
        #expect(Self.pipelinesMade(runtime) == 2)
    }

    /// Rejected once prepared, the overlay plan keeps the current one and the overlays before, so later recompiles
    /// neither prepare nor compile it again.
    @Test func overlaysRejectedAfterPreparationAreNotTriedAgain() throws {
        let runtime = MockDisplayRuntime(rejectsOverlays: true, requiresPreparation: { Self.blendsOverlays($0) })
        let compiler = try Self.compiler(runtime)
        let current = try #require(Self.built(compiler.compile(for: Self.target, overlays: false))).plan
        let candidate = try #require(Self.candidate(compiler.compile(for: Self.target, overlays: true)))
        compiler.didPrepare(candidate.plan)
        #expect(throws: MockError.self) { try compiler.compile(for: Self.target, overlays: compiler.overlays) }
        #expect(compiler.plan == current)
        #expect(!compiler.overlays)

        var resized = Self.target
        resized.size = PixelSize(width: 640, height: 360)
        let made = try #require(Self.built(compiler.compile(for: resized, overlays: compiler.overlays)))
        #expect(!Self.blendsOverlays(made.plan))
        #expect(runtime.preparations.withLock { $0.count } == 0, "The compiler only asks; the binding prepares")
    }

    /// Before a pipeline exists, an overlay plan rejected once prepared still falls back to the plan without overlays.
    @Test func overlaysRejectedAfterPreparationFallBackWithoutAPipeline() throws {
        let runtime = MockDisplayRuntime(rejectsOverlays: true, requiresPreparation: { Self.blendsOverlays($0) })
        let compiler = try Self.compiler(runtime)
        let candidate = try #require(Self.candidate(compiler.compile(for: Self.target, overlays: true)))
        #expect(compiler.plan == nil)
        compiler.didPrepare(candidate.plan)
        let made = try #require(Self.built(compiler.compile(for: Self.target, overlays: compiler.overlays)))
        #expect(!Self.blendsOverlays(made.plan))
        #expect(!compiler.overlays)
    }

    /// Each candidate is prepared at most once before a pipeline: nodes rejected once prepared fall through to the
    /// plan without them, which is prepared in turn.
    @Test func candidatesRejectedAfterPreparationFallThrough() throws {
        let runtime = MockDisplayRuntime(rejectsNodes: true, requiresPreparation: { _ in true })
        let compiler = try Self.compiler(runtime, nodes: [MockShaderNode("sharpen")])
        let withNodes = try #require(Self.candidate(compiler.compile(for: Self.target, overlays: false)))
        #expect(withNodes.nodes.count == 1)
        compiler.didPrepare(withNodes.plan)
        let plain = try #require(Self.candidate(compiler.compile(for: Self.target, overlays: false)))
        #expect(plain.nodes.isEmpty)
        compiler.didPrepare(plain.plan)
        let made = try #require(Self.built(compiler.compile(for: Self.target, overlays: false)))
        #expect(made.plan == plain.plan)
        #expect(runtime.nodes.withLock { $0 } == [[]])
        // A new pipeline forgets what was prepared: the plan with nodes is prepared once more, then rejected at once.
        let again = try #require(Self.candidate(compiler.compile(for: Self.target, overlays: false)))
        #expect(again.plan == withNodes.plan)
        compiler.didPrepare(again.plan)
        #expect(try Self.isUnchanged(compiler.compile(for: Self.target, overlays: false)))
        #expect(try Self.isUnchanged(compiler.compile(for: Self.target, overlays: false)))
    }
}
