import Metal

/// `flow_invert`'s pipeline, shared by `InvertNode` and `InvertFilterNode`: reads and writes a texture's components.
// @unchecked Sendable: immutable after init; Metal objects are thread-safe to use from one encoder at a time.
struct InvertKernel: @unchecked Sendable {
    let device: any MTLDevice
    private let state: any MTLComputePipelineState
    private let table: any MTL4ArgumentTable
    private let threadgroup: MTLSize

    init(context: Metal4Context) throws(MetalError) {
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

    /// Its pipeline state belongs to the device it was made on.
    func check(_ device: any MTLDevice) throws(MetalError) {
        guard device.registryID == self.device.registryID else { throw .unsupportedDevice }
    }

    func dispatch(_ encoder: any MTL4ComputeCommandEncoder, input: any MTLTexture, output: any MTLTexture) {
        table.setTexture(input.gpuResourceID, index: 0)
        table.setTexture(output.gpuResourceID, index: 1)
        encoder.setComputePipelineState(state)
        encoder.setArgumentTable(table)
        encoder.dispatchThreads(
            threadsPerGrid: MTLSize(width: output.width, height: output.height, depth: 1),
            threadsPerThreadgroup: threadgroup
        )
    }
}
