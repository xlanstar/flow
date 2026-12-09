@testable import FlowMetal
import CoreVideo
import FlowModuleAPI
import FlowShaderABI
import Metal
import Testing

extension Trait where Self == ConditionTrait {
    /// Skips where there is no Metal 4 GPU, as on a virtual machine's paravirtual GPU.
    static var requiresMetal4: Self {
        .enabled(if: MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) == true, "Requires a Metal 4 GPU")
    }
}

/// Encodes node passes as `Metal4DisplayRuntime` does, on a queue of its own, and waits for the GPU.
final class NodePassRunner {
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

    /// A shared `rgba32Float` texture of `pixel(x, y)`.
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
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: values, bytesPerRow: width * 16)
        return texture
    }

    func pixels(of texture: any MTLTexture) -> [SIMD4<Float>] {
        var pixels = [SIMD4<Float>](repeating: .zero, count: texture.width * texture.height)
        pixels.withUnsafeMutableBytes { bytes in
            guard let address = bytes.baseAddress else { return }
            texture.getBytes(address, bytesPerRow: texture.width * 16, from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        }
        return pixels
    }

    /// A pass from `input` to `output`, with `bindings`, `scratch`, and this frame's `FlowFrameInfo.frame`.
    func pass(
        input: any MTLTexture,
        output: any MTLTexture,
        inputTransform: TextureTransform = .identity,
        inputMultiplier: Float = 1,
        headroom: Double = 1,
        bindings: Metal4NodeBindings = Metal4NodeBindings(),
        scratch: [any MTLTexture] = [],
        frame: UInt32 = 0
    ) -> Metal4NodePass {
        Metal4NodePass(
            input: input,
            inputTransform: inputTransform,
            output: output,
            uniforms: uniforms.contents(),
            uniformAddress: uniforms.gpuAddress,
            headroom: headroom,
            inputMultiplier: inputMultiplier,
            bindings: bindings,
            scratch: scratch,
            frameInfo: FlowFrameInfo(size: .zero, textureOffset: .zero, frame: frame, random: 0, transfer: FLOW_TRANSFER_SDR)
        )
    }

    /// The planes of a 4 × 4 NV12 frame, as `Metal4NodeBindings` take decoded planes.
    func decodedPlanes() throws -> SourceTextures {
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var created: CVPixelBuffer?
        CVPixelBufferCreate(nil, 4, 4, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attributes as CFDictionary, &created)
        guard let buffer = created, let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue(),
              let planes = SourceTextures.make(surface, of: buffer, device: device, descriptor: SourceTextures.makeDescriptor())
        else { throw RunnerError.texture }
        return planes
    }

    /// Runs `encode` in one compute encoder, with `textures` resident, and waits for the GPU.
    func run(textures: [any MTLTexture], _ encode: (any MTL4ComputeCommandEncoder) -> Void) throws {
        let encoder = try begin(textures: textures)
        encode(encoder)
        try end(encoder, commits: true)
    }

    /// A compute encoder of a new command buffer, with `textures` resident.
    func begin(textures: [any MTLTexture]) throws -> any MTL4ComputeCommandEncoder {
        let residency = try device.makeResidencySet(descriptor: MTLResidencySetDescriptor())
        residency.addAllocations(textures + [uniforms])
        residency.commit()
        allocator.reset()
        commandBuffer.beginCommandBuffer(allocator: allocator)
        commandBuffer.useResidencySet(residency)
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw RunnerError.encoder }
        return encoder
    }

    /// Ends `encoder` and its command buffer; if `commits`, runs it and waits for the GPU.
    func end(_ encoder: any MTL4ComputeCommandEncoder, commits: Bool) throws {
        encoder.endEncoding()
        commandBuffer.endCommandBuffer()
        guard commits else { return }
        queue.commit([commandBuffer])
        submitted += 1
        queue.signalEvent(event, value: submitted)
        guard event.wait(untilSignaledValue: submitted, timeoutMS: 5000) else { throw RunnerError.timedOut }
    }

    enum RunnerError: Error {
        case noMetal4
        case texture
        case encoder
        case timedOut
    }
}
