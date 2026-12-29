@_spi(Benchmark) @testable import FlowMetal
import FlowMedia
import FlowModuleAPI
import Synchronization
import Testing

/// `Metal4DisplayRuntime.isPipelinePrepared` and `preparePipeline` (docs/architecture/rendering.md#compilation), each on a
/// context of its own: no prewarm, nothing cached, its own count of compiled states.
@Suite(.timeLimit(.minutes(1)), .requiresMetal4)
struct PreparationTests {
    static let size = PixelSize(width: 32, height: 16)

    /// Plans whose pipeline states are not prewarmed.
    enum PlanCase: CaseIterable, Sendable {
        case overlay
        case adjusted
        case luma
        case triPlanar
        /// A shader node's pass between two fused passes.
        case shaderNode
        /// A sampler fetching `scale`'s input, with the overlay: `redrawPasses` too.
        case sampledWithOverlay

        static let minimal = makePlan(source: size, format: .nv12, color: .bt709, output: size)

        var plan: DisplayPlan {
            switch self {
            case .overlay: overlaid(Self.minimal)
            case .adjusted: FlowMetalTests.adjusted(
                    Self.minimal,
                    DisplayStep.ColorAdjust(transfer: .bt709, saturation: 1.3, contrast: 0.8, brightness: 0.1, gamma: 2)
                )
            case .luma: makePlan(source: PreparationTests.size, format: .gray, color: .bt709, output: PreparationTests.size)
            case .triPlanar: makePlan(source: PreparationTests.size, format: .yuv420p, color: .bt709, output: PreparationTests.size)
            case .shaderNode: MultiPassPlans.main(Self.minimal, nodes: 1)
            case .sampledWithOverlay: MultiPassPlans.sampled(overlaid(Self.minimal))
            }
        }

        func nodes(_ context: Metal4Context) throws -> [any ShaderNode] {
            switch self {
            case .shaderNode: try [InvertNode(id: "invert", hook: .main, context: context)]
            case .sampledWithOverlay: [SourceSampler("preparation-bilinear", body: SourceSampler.bilinear)]
            default: []
            }
        }
    }

    /// A runtime on a fresh context, and a connection to draw with.
    struct Fresh {
        let context: Metal4Context
        let runtime: Metal4DisplayRuntime
        let connection: Metal4DisplayConnection

        init() throws {
            context = try Metal4Context()
            runtime = Metal4DisplayRuntime(context: context)
            connection = try connect(runtime, OffscreenPresenter(size: PreparationTests.size, pixelFormat: .bgra8Unorm))
        }

        var compiled: Int { context.compiledStates.load(ordering: .relaxed) }
    }

    @Test(arguments: PlanCase.allCases)
    func preparedPlanMakesItsPipelineWithoutCompiling(_ planCase: PlanCase) async throws {
        let fresh = try Fresh()
        let plan = planCase.plan
        let nodes = try planCase.nodes(fresh.context)
        #expect(!fresh.runtime.isPipelinePrepared(for: plan, nodes: nodes))

        await fresh.runtime.preparePipeline(for: plan, nodes: nodes)
        #expect(fresh.runtime.isPipelinePrepared(for: plan, nodes: nodes))
        let compiled = fresh.compiled
        #expect(compiled > 0)
        _ = try fresh.connection.makePipeline(plan, nodes: nodes)
        #expect(fresh.compiled == compiled, "makePipeline compiles nothing")
    }

    /// What `makePipeline` compiles is exactly what readiness checks: the variants of `DisplayEncoder.kernels(of:)`.
    @Test(arguments: PlanCase.allCases)
    func makePipelineCompilesTheKernelsOfThePlan(_ planCase: PlanCase) throws {
        let fresh = try Fresh()
        let plan = planCase.plan
        let nodes = try planCase.nodes(fresh.context)
        let variants = try Set(DisplayEncoder.kernels(of: plan, nodes: nodes).flatMap(\.variants))
        _ = try fresh.connection.makePipeline(plan, nodes: nodes)
        #expect(fresh.compiled == variants.count)
        #expect(fresh.context.hasPipelineStates(for: variants))
        #expect(fresh.runtime.isPipelinePrepared(for: plan, nodes: nodes), "Nodes prepared by makePipeline count too")
    }

    @Test func concurrentPreparationsCompileEachStateOnce() async throws {
        let fresh = try Fresh()
        let plan = PlanCase.sampledWithOverlay.plan
        let nodes = try PlanCase.sampledWithOverlay.nodes(fresh.context)
        let variants = try Set(DisplayEncoder.kernels(of: plan, nodes: nodes).flatMap(\.variants))
        async let first: Void = fresh.runtime.preparePipeline(for: plan, nodes: nodes)
        async let second: Void = fresh.runtime.preparePipeline(for: plan, nodes: nodes)
        _ = await (first, second)
        #expect(fresh.compiled == variants.count)
    }

    /// A load racing the prewarm joins its compiles instead of compiling the same states again.
    @Test func preparationJoinsThePrewarm() async throws {
        let fresh = try Fresh()
        async let prewarm: Void = fresh.context.prewarmPipelines()
        async let preparation: Void = fresh.runtime.preparePipeline(for: PlanCase.minimal, nodes: [])
        _ = await (prewarm, preparation)
        #expect(fresh.compiled == KernelVariant.prewarmed.count)
        #expect(fresh.runtime.isPipelinePrepared(for: PlanCase.minimal, nodes: []))
    }

    @Test func unpreparedNodeLeavesThePlanUnprepared() async throws {
        let fresh = try Fresh()
        let plan = PlanCase.sampledWithOverlay.plan
        try await fresh.runtime.preparePipeline(for: plan, nodes: PlanCase.sampledWithOverlay.nodes(fresh.context))
        // Another instance of the same type and id: its pipeline states are cached, but it was never prepared.
        let other = try PlanCase.sampledWithOverlay.nodes(fresh.context)
        #expect(!fresh.runtime.isPipelinePrepared(for: plan, nodes: other))
    }

    /// A plan this runtime cannot run is reported prepared: `makePipeline` throws for it before compiling anything.
    @Test func foreignNodesNeedNoPreparation() throws {
        let fresh = try Fresh()
        let plan = MultiPassPlans.main(PlanCase.minimal, nodes: 1)
        #expect(fresh.runtime.isPipelinePrepared(for: plan, nodes: [ForeignNode()]))
        #expect(throws: MetalError.self) { try fresh.connection.makePipeline(plan, nodes: [ForeignNode()]) }
        #expect(fresh.compiled == 0)
    }
}
