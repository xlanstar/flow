public import FlowModuleAPI

/// The Metal 4 `DisplayRuntime` (docs/architecture/rendering.md#displayruntime, docs/architecture/modules.md#metal).
/// Minimal: built-in steps fused into a single pass.
///
/// Pipeline states live in the shared context, so a new plan (e.g. a window resize) never compiles shaders; those a plan
/// needs for the first time are compiled by `preparePipeline`, off the main actor. Per-presenter
/// GPU resources live in each `Metal4DisplayConnection`; thumbnails draw through a `Metal4ImageRenderer` of their own,
/// and Frame Graph segments are `Metal4FrameSegment`s (`FrameRuntime`).
@_spi(Benchmark) public final class Metal4DisplayRuntime: DisplayRuntime, ImageRuntime {
    public static let runtimeID = RuntimeID("metal4")

    public var id: RuntimeID { Self.runtimeID }

    /// Every layout: `DisplayProgram` samples them all.
    public let acceptedPixelFormats = Set(VideoPixelFormat.allCases)

    /// Every step: `DisplayProgram` runs them all.
    public let supportedSteps = Set(DisplayStep.Kind.allCases)

    /// A command buffer keeps its frame's textures until the GPU finishes.
    public static let maxFramesInFlight = FrameSubmitter.maxFramesInFlight
    public var maxFramesInFlight: Int { Self.maxFramesInFlight }

    let context: Metal4Context

    init(context: Metal4Context) {
        self.context = context
    }

    /// A runtime outside a module activation, e.g. for benchmarks; compiles pipelines on first use (no prewarm).
    public convenience init() throws(MetalError) {
        try self.init(context: Metal4Context())
    }

    /// `FlowMetal` presenters (`MetalPresenter`).
    public func accepts(_ presenter: any Presenter) -> Acceptance {
        presenter is any MetalPresenter ? .accepted : .rejected(reason: "not a FlowMetal presenter")
    }

    /// A `Metal4DisplayConnection`, which owns the GPU resources that draw into `presenter`.
    public func connect(_ presenter: any Presenter) throws -> any DisplayConnection {
        guard let surface = presenter as? any MetalPresenter else { throw MetalError.unsupportedPresenter }
        return try Metal4DisplayConnection(surface: surface, context: context)
    }

    /// Whether `plan`'s nodes were prepared and its pipeline states compiled (`DisplayEncoder.kernels(of:nodes:)`).
    public func isPipelinePrepared(for plan: DisplayPlan, nodes: [any ShaderNode]) -> Bool {
        // `makePipeline` throws for such a plan before compiling any pipeline state.
        guard let kernels = try? DisplayEncoder.kernels(of: plan, nodes: nodes) else { return true }
        return nodes.allSatisfy(context.isPrepared) && context.hasPipelineStates(for: kernels.flatMap(\.variants))
    }

    /// Prepares `plan`'s nodes, then compiles its pipeline states not cached, concurrently.
    public func preparePipeline(for plan: DisplayPlan, nodes: [any ShaderNode]) async {
        guard let kernels = try? DisplayEncoder.kernels(of: plan, nodes: nodes),
              let prepared = try? DisplayEncoder.runnable(nodes, context: context) else { return }
        let compiles = kernels.flatMap { kernel in
            let function = kernel.program.sampler.flatMap { prepared[$0].function }
            return kernel.variants.map { Metal4Context.Kernel(variant: $0, sampler: function) }
        }
        await context.preparePipelineStates(compiles)
    }

    public func makeImageRenderer() throws -> any ImageRenderer {
        try Metal4ImageRenderer(context: context)
    }
}
