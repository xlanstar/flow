public import FlowModuleAPI
public import Metal

/// 1 − R'G'B' at its hook, in a pass of its own: a cheap `Metal4ShaderNode` for multi-pass benchmarks and tests
/// (docs/benchmark.md#scenarios-and-corpus). Twice is the identity.
@_spi(Benchmark) public final class InvertNode: Metal4ShaderNode, Sendable {
    public let descriptor: NodeDescriptor
    private let kernel: InvertKernel

    /// Compiles its pipeline state on the system default device.
    public convenience init(id: String = "invert", hook: Hook = .main) throws(MetalError) {
        try self.init(id: id, hook: hook, context: Metal4Context())
    }

    init(id: String, hook: Hook, context: Metal4Context) throws(MetalError) {
        descriptor = NodeDescriptor(id: id, placement: .display(hook), isPointwise: true)
        kernel = try InvertKernel(context: context)
    }

    public func configure(input: NodeSpec, context: NodeContext) -> NodeTextures { NodeTextures(output: input) }

    public func setQuality(_ level: Int) {}

    /// Its pipeline state belongs to the device it was made on.
    public func prepare(device: any MTLDevice) throws {
        try kernel.check(device)
    }

    public func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) {
        kernel.dispatch(encoder, input: pass.input, output: pass.output)
    }
}
