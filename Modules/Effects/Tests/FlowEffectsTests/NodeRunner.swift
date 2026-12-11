@testable import FlowEffects
@testable import FlowMetal
import FlowModuleAPI
import Metal

/// Runs one sampler on float textures, as `Metal4DisplayRuntime` does, and reads its output back.
final class NodeRunner {
    let device: any MTLDevice
    private let queue: any MTL4CommandQueue
    private let allocator: any MTL4CommandAllocator
    private let commandBuffer: any MTL4CommandBuffer
    private let uniforms: any MTLBuffer
    private let event: any MTLSharedEvent
    private var submitted: UInt64 = 0

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), device.supportsFamily(.metal4),
              let queue = device.makeMTL4CommandQueue(),
              let allocator = device.makeCommandAllocator(),
              let commandBuffer = device.makeCommandBuffer(),
              let uniforms = device.makeBuffer(length: Metal4NodePass.uniformLength, options: .storageModeShared),
              let event = device.makeSharedEvent()
        else { throw RunnerError.noMetal4 }
        self.device = device
        self.queue = queue
        self.allocator = allocator
        self.commandBuffer = commandBuffer
        self.uniforms = uniforms
        self.event = event
    }

    /// A `width` × `height` texture of `pixel(x, y)`.
    func texture(width: Int, height: Int, pixel: (Int, Int) -> SIMD4<Float> = { _, _ in .zero }) throws -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw RunnerError.texture }
        var values: [SIMD4<Float>] = []
        for y in 0..<height {
            for x in 0..<width {
                values.append(pixel(x, y))
            }
        }
        texture.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0,
            withBytes: values,
            bytesPerRow: width * MemoryLayout<SIMD4<Float>>.stride
        )
        return texture
    }

    /// Runs `sampler` with `state`, its `NodeTextures.state`, as the display pass would at 1:1 placement: once per
    /// output pixel, at its center.
    func run(
        _ sampler: any Metal4SamplerNode,
        state: (any NodeState)? = nil,
        input: any MTLTexture,
        width: Int,
        height: Int
    ) throws -> Image {
        let pipeline = try samplerPipeline(sampler.prepare(device: device))
        let descriptor = MTL4ArgumentTableDescriptor()
        descriptor.maxTextureBindCount = 2
        descriptor.maxBufferBindCount = 1
        let table = try device.makeArgumentTable(descriptor: descriptor)
        sampler.encode(uniforms: uniforms.contents(), headroom: 1, state: state)
        return try run(input: input, width: width, height: height, residency: sampler.residencySet) { encoder, output in
            table.setTexture(input.gpuResourceID, index: 0)
            table.setTexture(output.gpuResourceID, index: 1)
            table.setAddress(uniforms.gpuAddress, index: 0)
            encoder.setComputePipelineState(pipeline)
            encoder.setArgumentTable(table)
            encoder.dispatchThreads(
                threadsPerGrid: MTLSize(width: width, height: height, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1)
            )
        }
    }

    /// A kernel that calls `flow_sample` as the display pass does, with `function` linked in under that name.
    private func samplerPipeline(_ function: MTL4FunctionDescriptor) throws -> any MTLComputePipelineState {
        let source = """
        #include <metal_stdlib>
        using namespace metal;
        [[visible]] float4 flow_sample(texture2d<float> input, float2 position, float2 scale, constant void *uniforms);
        [[kernel]] void run_sampler(texture2d<float> input [[texture(0)]], texture2d<float, access::write> output [[texture(1)]],
                                    constant uchar *data [[buffer(0)]], uint2 pixel [[thread_position_in_grid]]) {
            const float2 size = float2(output.get_width(), output.get_height());
            if (any(float2(pixel) >= size)) { return; }
            const float2 scale = float2(input.get_width(), input.get_height()) / size;
            output.write(flow_sample(input, (float2(pixel) + 0.5f) / size, scale, data), pixel);
        }
        """
        let kernel = MTL4LibraryFunctionDescriptor()
        kernel.name = "run_sampler"
        kernel.library = try device.makeLibrary(source: source, options: nil)
        let linking = MTL4StaticLinkingDescriptor()
        linking.privateFunctionDescriptors = [Metal4Context.linkedSampler(function)]
        let descriptor = MTL4ComputePipelineDescriptor()
        descriptor.computeFunctionDescriptor = kernel
        descriptor.staticLinkingDescriptor = linking
        return try device.makeCompiler(descriptor: MTL4CompilerDescriptor()).makeComputePipelineState(descriptor: descriptor)
    }

    /// Encodes with `encode` from `input` into a new `width` × `height` texture; its pixels, row by row.
    private func run(
        input: any MTLTexture,
        width: Int,
        height: Int,
        residency nodeResidency: (any MTLResidencySet)?,
        encode: (any MTL4ComputeCommandEncoder, any MTLTexture) -> Void
    ) throws -> Image {
        let output = try texture(width: width, height: height)
        guard let residency = try? device.makeResidencySet(descriptor: MTLResidencySetDescriptor()) else { throw RunnerError.texture }
        residency.addAllocations([input, output, uniforms])
        residency.commit()
        allocator.reset()
        commandBuffer.beginCommandBuffer(allocator: allocator)
        commandBuffer.useResidencySet(residency)
        if let nodeResidency { commandBuffer.useResidencySet(nodeResidency) }
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw RunnerError.encoder }
        encode(encoder, output)
        encoder.endEncoding()
        commandBuffer.endCommandBuffer()
        queue.commit([commandBuffer])
        submitted += 1
        queue.signalEvent(event, value: submitted)
        guard event.wait(untilSignaledValue: submitted, timeoutMS: 5000) else { throw RunnerError.timedOut }
        var pixels = [SIMD4<Float>](repeating: .zero, count: width * height)
        pixels.withUnsafeMutableBytes { bytes in
            guard let address = bytes.baseAddress else { return }
            output.getBytes(
                address,
                bytesPerRow: width * MemoryLayout<SIMD4<Float>>.stride,
                from: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0
            )
        }
        return Image(width: width, pixels: pixels)
    }

    struct Image {
        let width: Int
        let pixels: [SIMD4<Float>]

        subscript(x: Int, y: Int) -> SIMD4<Float> { pixels[y * width + x] }
    }

    enum RunnerError: Error {
        case noMetal4
        case texture
        case encoder
        case timedOut
    }
}
