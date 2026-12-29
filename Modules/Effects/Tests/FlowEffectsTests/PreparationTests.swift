@testable import FlowEffects
@_spi(Benchmark) @testable import FlowMetal
import FlowMedia
import FlowModuleAPI
import Synchronization
import Testing

/// A plan whose `scale` the module's sampler replaces, prepared off the main actor
/// (docs/architecture/rendering.md#compilation).
@Suite(.timeLimit(.minutes(1)), .requiresMetal4)
struct PreparationTests {
    static let source = PixelSize(width: 16, height: 16)
    static let output = PixelSize(width: 32, height: 32)

    /// 4:4:4 source to `MAIN`, then `node` resamples it to the target, as `FlowGraph` places a `scale` sampler.
    static func sampledPlan(_ node: any Metal4SamplerNode) -> DisplayPlan {
        let first = FusedPass(
            fetch: .source(.init(chromaUpsample: nil, yuvToRGB: .init(matrix: .bt709, range: .limited, bitDepth: 8))),
            output: .texture(.main)
        )
        let scaled = FusedPass(fetch: .sampler(node: .init(index: 0, id: node.descriptor.id, isSampler: true), input: .main), output: .target)
        return DisplayPlan(
            source: .init(size: source, pixelFormat: .nv24, color: .bt709),
            output: .init(
                size: output,
                pixelFormat: .bgra8Unorm,
                color: OutputColor(primaries: .bt709, transfer: .bt709, dynamicRange: .standard, toneMapping: .none)
            ),
            geometry: .init(
                rotation: .none,
                mirrored: false,
                displaySize: source,
                destination: PixelRect(x: 0, y: 0, width: output.width, height: output.height)
            ),
            passes: [.fused(first), .fused(scaled)],
            textures: [DisplayTexture(name: .main, size: source, pixelFormat: .rgba16Float)]
        )
    }

    @Test(arguments: ScalerFilter.allCases)
    func scalerPlanIsPreparedOffTheMainActor(_ filter: ScalerFilter) async throws {
        let context = try Metal4Context()
        let runtime = Metal4DisplayRuntime(context: context)
        let node = try ScalerNode(filter)
        let plan = Self.sampledPlan(node)
        #expect(!runtime.isPipelinePrepared(for: plan, nodes: [node]))

        await runtime.preparePipeline(for: plan, nodes: [node])
        #expect(runtime.isPipelinePrepared(for: plan, nodes: [node]))
        let compiled = context.compiledStates.load(ordering: .relaxed)
        let presenter = OffscreenPresenter(size: Self.output, pixelFormat: .bgra8Unorm)
        _ = try runtime.connect(presenter).makePipeline(plan, nodes: [node], states: [nil])
        #expect(context.compiledStates.load(ordering: .relaxed) == compiled, "makePipeline compiles nothing")
    }
}
