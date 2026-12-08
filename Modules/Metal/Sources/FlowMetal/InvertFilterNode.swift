public import FlowModuleAPI
public import Metal

/// 1 − every sample of every plane: a cheap `Metal4FilterNode` for tests of Metal 4 Frame Graph segments
/// (docs/architecture/modules.md#metal). Twice is the identity.
@_spi(Benchmark) public final class InvertFilterNode: Metal4FilterNode, Sendable {
    public let descriptor: NodeDescriptor
    /// Layouts whose samples sit in the high bits, so 1 − x stays a code of the layout.
    public let pixelFormats = VideoPixelFormat.allCases.filter { $0.alignment == .high }
    // `InvertNode`'s kernel: it reads and writes each plane's components as R'G'B'.
    private let kernel: InvertKernel

    /// Compiles its pipeline state on the system default device.
    public convenience init(id: String = "invert") throws(MetalError) {
        try self.init(id: id, context: Metal4Context())
    }

    init(id: String, context: Metal4Context) throws(MetalError) {
        descriptor = NodeDescriptor(id: id, placement: .frame)
        kernel = try InvertKernel(context: context)
    }

    public func setQuality(_ level: Int) {}

    /// Its pipeline state belongs to the device it was made on; the output is of the input's spec.
    public func prepare(input: StreamSpec, device: any MTLDevice) throws -> StreamSpec {
        try kernel.check(device)
        return input
    }

    /// One dispatch per plane; planes are independent, so none waits for another.
    public func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4FramePass) {
        for plane in 0..<pass.output.count {
            kernel.dispatch(encoder, input: pass.input[plane], output: pass.output[plane])
        }
    }
}
