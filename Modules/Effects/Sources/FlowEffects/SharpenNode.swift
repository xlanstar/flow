public import FlowMetal
public import FlowModuleAPI
import FlowPlayerAPI
public import Metal

/// A `scaled` sampler: contrast-adaptive sharpening by `render.sharpen` (docs/architecture/modules.md#effects); left out
/// at 0, so the plan is the one without it.
public final class SharpenNode: Metal4SamplerNode, Sendable {
    public let descriptor = NodeDescriptor(
        id: "sharpen",
        placement: .display(.scaled),
        isSampler: true,
        properties: [PropertyKey<Int>.renderSharpen.name]
    )
    private let shaders: EffectsShaders

    struct Off: Error {}

    /// The lobe of the strength a plan configured.
    final class State: NodeState {
        let peak: Float

        init(peak: Float) {
            self.peak = peak
        }
    }

    init(shaders: EffectsShaders) {
        self.shaders = shaders
    }

    /// On the system default device.
    public convenience init() throws(EffectsError) {
        try self.init(shaders: EffectsShaders())
    }

    /// The negative lobe at full contrast for `strength` in 1...100: CAS's sharpness 0...1.
    static func peak(strength: Int) -> Float {
        let sharpness = Float(strength) / 100
        return -1 / (8 + (5 - 8) * sharpness)
    }

    public func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        let strength = context.properties[PropertyKey<Int>.renderSharpen.name].flatMap(Int.init(propertyValue:)) ?? 0
        guard strength > 0 else { throw Off() }
        return NodeTextures(output: input, state: State(peak: Self.peak(strength: min(strength, 100))))
    }

    public func setQuality(_ level: Int) {}

    public func prepare(device: any MTLDevice) throws -> MTL4FunctionDescriptor {
        try shaders.function("effects_sharpen", on: device)
    }

    public func encode(uniforms: UnsafeMutableRawPointer, headroom: Double, state: (any NodeState)?) {
        let lobe = (state as? State)?.peak ?? 0
        uniforms.storeBytes(of: SharpenUniforms(peak: SIMD4(lobe, 0, 0, 0)), as: SharpenUniforms.self)
    }
}

/// Mirrors `effects::SharpenUniforms`.
struct SharpenUniforms {
    var peak: SIMD4<Float>
}
