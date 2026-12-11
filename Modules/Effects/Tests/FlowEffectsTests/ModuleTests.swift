@testable import FlowMetal
import FlowEffects
import FlowModuleAPI
import FlowPlayerAPI
import FlowTestSupport
import Testing

@Suite("EffectsModule", .requiresMetal4)
@MainActor
struct ModuleTests {
    @Test("Activation registers the scalers in preference order, the sharpen node, and render.sharpen")
    func activationRegisters() throws {
        let registrar = RecordingComponentRegistrar()
        try EffectsModule().activate(registrar.context)
        let vocabulary = registrar.vocabulary
        #expect(registrar.renderNodes.map(\.descriptor.id) == ["lanczos", "ewa-lanczos", "spline36", "catmull-rom", "mitchell", "sharpen"])
        #expect(registrar.renderNodes.map(\.descriptor.placement) == Array(repeating: .display(.scale), count: 5) + [.display(.scaled)])
        let sharpen = try #require(vocabulary.properties.first)
        #expect(vocabulary.properties.map(\.name) == ["render.sharpen"])
        #expect(sharpen.isSavable)
        #expect(sharpen.defaultValue.propertyValue == .int(0))
        #expect(sharpen.normalize(150) == 100)
        #expect(sharpen.normalize(-5) == 0)
    }

    @Test("Every node is a sampler the display pass links")
    func nodesLink() throws {
        let registrar = RecordingComponentRegistrar()
        try EffectsModule().activate(registrar.context)
        let metal = try Metal4Context()
        for case let node as any Metal4SamplerNode in registrar.renderNodes {
            #expect(node.descriptor.isSampler)
            var variant = KernelVariant.rgb(writesOutput: false)
            variant.sampler = node.functionKey
            _ = try metal.pipelineState(for: variant, sampler: node.prepare(device: metal.device))
        }
        #expect(registrar.renderNodes.allSatisfy { $0 is any Metal4SamplerNode })
    }
}
