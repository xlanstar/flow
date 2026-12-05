public import FlowModuleAPI
public import Metal

/// 1 − every sample of every plane: a cheap `Metal4FilterNode` for tests of Metal 4 Frame Graph segments
/// (docs/architecture/modules.md#metal). Twice is the identity.
// @unchecked Sendable: immutable after init; Metal objects are thread-safe to use from one encoder at a time.
@_spi(Benchmark) public final class InvertFilterNode: Metal4FilterNode, @unchecked Sendable {
    public let descriptor: NodeDescriptor
    /// Layouts whose samples sit in the high bits, so 1 − x stays a code of the layout.
    public let pixelFormats = VideoPixelFormat.allCases.filter { $0.alignment == .high }
    private let device: any MTLDevice
    private let state: any MTLComputePipelineState
    private let table: any MTL4ArgumentTable
    private let threadgroup: MTLSize

    /// Compiles its pipeline state on the system default device.
    public convenience init(id: String = "invert") throws(MetalError) {
        try self.init(id: id, context: Metal4Context())
    }

    init(id: String, context: Metal4Context) throws(MetalError) {
        descriptor = NodeDescriptor(id: id, placement: .frame)
        device = context.device
        // `InvertNode`'s kernel: it reads and writes each plane's components as R'G'B'.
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

    public func setQuality(_ level: Int) {}

    /// Its pipeline state belongs to the device it was made on; the output is of the input's spec.
    public func prepare(input: StreamSpec, device: any MTLDevice) throws -> StreamSpec {
        guard device.registryID == self.device.registryID else { throw MetalError.unsupportedDevice }
        return input
    }

    /// One dispatch per plane; planes are independent, so none waits for another.
    public func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4FramePass) {
        encoder.setComputePipelineState(state)
        for plane in 0..<pass.output.count {
            let output = pass.output[plane]
            table.setTexture(pass.input[plane].gpuResourceID, index: 0)
            table.setTexture(output.gpuResourceID, index: 1)
            encoder.setArgumentTable(table)
            encoder.dispatchThreads(
                threadsPerGrid: MTLSize(width: output.width, height: output.height, depth: 1),
                threadsPerThreadgroup: threadgroup
            )
        }
    }
}
