public import FlowModuleAPI
public import Metal

/// 1 − R'G'B' at its hook, in a pass of its own: a cheap `Metal4ShaderNode` for multi-pass benchmarks and tests
/// (docs/benchmark.md#情境與語料). Twice is the identity.
// @unchecked Sendable: immutable after init; Metal objects are thread-safe to use from one encoder at a time.
@_spi(Benchmark) public final class InvertNode: Metal4ShaderNode, @unchecked Sendable {
    public let descriptor: NodeDescriptor
    private let device: any MTLDevice
    private let state: any MTLComputePipelineState
    private let table: any MTL4ArgumentTable
    private let threadgroup: MTLSize

    /// Compiles its pipeline state on the system default device.
    public convenience init(id: String = "invert", hook: Hook = .main) throws(MetalError) {
        try self.init(id: id, hook: hook, context: Metal4Context())
    }

    init(id: String, hook: Hook, context: Metal4Context) throws(MetalError) {
        descriptor = NodeDescriptor(id: id, placement: .display(hook), isPointwise: true)
        device = context.device
        state = try context.compilePipelineState(function: "flow_invert")
        let tableDescriptor = MTL4ArgumentTableDescriptor()
        tableDescriptor.maxTextureBindCount = 2
        do {
            table = try device.makeArgumentTable(descriptor: tableDescriptor)
        } catch {
            throw .commandQueueCreation
        }
        let width = state.threadExecutionWidth
        threadgroup = MTLSize(width: width, height: max(state.maxTotalThreadsPerThreadgroup / width / 2, 1), depth: 1)
    }

    public func configure(input: NodeSpec, context: NodeContext) -> NodeSpec { input }

    public func setQuality(_ level: Int) {}

    /// Its pipeline state belongs to the device it was made on.
    public func prepare(device: any MTLDevice) throws {
        guard device.registryID == self.device.registryID else { throw MetalError.unsupportedDevice }
    }

    public func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) {
        let output = pass.output
        table.setTexture(pass.input.gpuResourceID, index: 0)
        table.setTexture(output.gpuResourceID, index: 1)
        encoder.setComputePipelineState(state)
        encoder.setArgumentTable(table)
        encoder.dispatchThreads(
            threadsPerGrid: MTLSize(width: output.width, height: output.height, depth: 1),
            threadsPerThreadgroup: threadgroup
        )
    }
}
