public import FlowMedia
public import FlowModuleAPI
public import Metal

/// Mixes the current frame and the next by the output's position, at a frame rate of its own: the simplest interpolator,
/// for tests and benchmarks of Metal 4 Frame Graph segments (docs/architecture/modules.md#metal).
// @unchecked Sendable: immutable after init; `encode` alone writes `position`, once the GPU has read it.
@_spi(Benchmark) public final class BlendFilterNode: Metal4FilterNode, @unchecked Sendable {
    public let descriptor: NodeDescriptor
    public let pixelFormats = VideoPixelFormat.allCases
    public let window = FrameWindow(after: 1)
    public let passesInputFrames = true
    public let residencySet: (any MTLResidencySet)?
    private let frameRate: FrameRate?
    private let device: any MTLDevice
    private let state: any MTLComputePipelineState
    private let table: any MTL4ArgumentTable
    /// `flow_blend`'s `position`.
    private let position: any MTLBuffer

    /// Compiles its pipeline state on the system default device. `frameRate`: of its output; `nil` for the input's.
    public convenience init(id: String = "blend", frameRate: FrameRate?) throws(MetalError) {
        try self.init(id: id, frameRate: frameRate, context: Metal4Context())
    }

    init(id: String, frameRate: FrameRate?, context: Metal4Context) throws(MetalError) {
        descriptor = NodeDescriptor(id: id, placement: .frame)
        self.frameRate = frameRate
        device = context.device
        state = try context.compilePipelineState(function: "flow_blend")
        let tableDescriptor = MTL4ArgumentTableDescriptor()
        tableDescriptor.maxTextureBindCount = 3
        tableDescriptor.maxBufferBindCount = 1
        guard let table = try? device.makeArgumentTable(descriptor: tableDescriptor),
              let set = try? device.makeResidencySet(descriptor: MTLResidencySetDescriptor())
        else { throw .commandQueueCreation }
        guard let position = device.makeBuffer(length: MemoryLayout<Float>.stride, options: .storageModeShared) else { throw .surfaceCreation }
        table.setAddress(position.gpuAddress, index: 0)
        set.addAllocation(position)
        set.commit()
        self.table = table
        self.position = position
        residencySet = set
    }

    public func setQuality(_ level: Int) {}

    /// Its pipeline state belongs to the device it was made on.
    public func prepare(input: StreamSpec, device: any MTLDevice) throws -> StreamSpec {
        guard device.registryID == self.device.registryID else { throw MetalError.unsupportedDevice }
        var output = input
        output.frameRate = frameRate ?? input.frameRate
        return output
    }

    /// One dispatch per plane; planes are independent, so none waits for another.
    public func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4FramePass) {
        position.contents().storeBytes(of: Float(pass.position), as: Float.self)
        let next = pass.frame(1).planes
        encoder.setComputePipelineState(state)
        encoder.setArgumentTable(table)
        for plane in 0..<pass.output.count {
            let output = pass.output[plane]
            table.setTexture(pass.input[plane].gpuResourceID, index: 0)
            table.setTexture(next[plane].gpuResourceID, index: 1)
            table.setTexture(output.gpuResourceID, index: 2)
            encoder.dispatchThreads(
                threadsPerGrid: MTLSize(width: output.width, height: output.height, depth: 1),
                threadsPerThreadgroup: MTLSize(width: state.threadExecutionWidth, height: 8, depth: 1)
            )
        }
    }
}
