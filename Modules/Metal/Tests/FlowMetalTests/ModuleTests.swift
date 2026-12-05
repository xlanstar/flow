@_spi(Benchmark) @testable import FlowMetal
import FlowModuleAPI
import FlowTestSupport
import Testing

extension Metal4Tests {
    @Suite("MetalModule")
    @MainActor
    struct ModuleTests {
        @Test("Activation registers the runtime, for the Display and the Frame Graph, and the presenter factory")
        func activationRegisters() throws {
            let registrar = RecordingComponentRegistrar()
            let module = MetalModule()
            try module.activate(registrar.context)

            #expect(registrar.displayRuntime?.id == Metal4DisplayRuntime.runtimeID)
            #expect(registrar.displayRuntime === module.runtime)
            #expect(registrar.displayRuntime is any FrameRuntime)
            #expect(registrar.presenters.map(\.id) == ["metal.layer"])
            module.deactivate()
            #expect(module.runtime == nil)
        }

        @Test("Every prewarmed specialization compiles from the build-time metallib")
        func allPipelinesCompile() throws {
            let context = try requireContext()
            #expect(KernelVariant.prewarmed.count == 12)
            for key in KernelVariant.prewarmed {
                _ = try context.pipelineState(for: key)
            }
        }

        @Test("The prewarm caches every prewarmed specialization, and later lookups return its states")
        func prewarmCachesEveryPipeline() async throws {
            _ = try requireContext()
            let context = try Metal4Context()
            await context.prewarmPipelines()
            for key in KernelVariant.prewarmed {
                let prewarmed = try #require(context.cachedPipelineState(for: key), "\(key)")
                #expect(try context.pipelineState(for: key) === prewarmed)
            }
        }
    }
}
