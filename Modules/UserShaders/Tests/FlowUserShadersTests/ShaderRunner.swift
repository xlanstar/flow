@testable import FlowMetal
@testable import FlowUserShaders
import CoreVideo
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import FlowShaderABI
import Foundation
import Metal
import Testing

/// Builds user shader nodes from source and runs them as `Metal4DisplayRuntime` does: one node pass into a float
/// texture, read back. A gray luma plane (`lumaCode`) is decoded plane 0, which nodes bind as `LUMA`.
final class ShaderRunner {
    let device: any MTLDevice
    let compiler: UserShaderCompiler
    private let queue: any MTL4CommandQueue
    private let allocator: any MTL4CommandAllocator
    private let commandBuffer: any MTL4CommandBuffer
    private let uniforms: any MTLBuffer
    private let event: any MTLSharedEvent
    private var submitted: UInt64 = 0
    /// An NV12 frame whose luma is `lumaCode` everywhere.
    private let source: SourceTextures
    static let lumaCode: UInt8 = 64

    init(cacheDirectory: URL? = nil) throws {
        guard let device = MTLCreateSystemDefaultDevice(), device.supportsFamily(.metal4),
              let queue = device.makeMTL4CommandQueue(),
              let allocator = device.makeCommandAllocator(),
              let commandBuffer = device.makeCommandBuffer(),
              let uniforms = device.makeBuffer(length: Metal4NodePass.uniformLength, options: .storageModeShared),
              let event = device.makeSharedEvent()
        else { throw RunnerError.noMetal4 }
        self.device = device
        compiler = try UserShaderCompiler(device: device, cacheDirectory: cacheDirectory)
        self.queue = queue
        self.allocator = allocator
        self.commandBuffer = commandBuffer
        self.uniforms = uniforms
        self.event = event
        source = try Self.lumaSource(device: device)
    }

    /// The nodes of `text`, every pass at every hook, as an instance with `arguments` makes them.
    func nodes(_ text: String, _ language: UserShaderLanguage = .glsl, arguments: [String: PropertyValue] = [:]) async throws -> [UserShaderNode] {
        let shader = try UserShader(parsing: text, language: language)
        return try UserShaderType.nodes(of: shader, named: "test.\(language.rawValue)", arguments: arguments, compiler: compiler)
    }

    /// `width` × `height` of `pixel(x, y)`.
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

    /// Runs `node` on `input` into a texture of the size it configures, with the decoded luma for its bindings.
    func run(
        _ node: UserShaderNode,
        input: any MTLTexture,
        inputTransform: TextureTransform = .identity,
        context: NodeContext? = nil,
        frameInfo: FlowFrameInfo = FlowFrameInfo(size: .zero, textureOffset: .zero, frame: 0, random: 0, transfer: FLOW_TRANSFER_SDR)
    ) throws -> Image {
        let size = PixelSize(width: input.width, height: input.height)
        let spec = NodeSpec(texture: TextureSpec(size: size, pixelFormat: .rgba16Float), transform: inputTransform)
        let luma = NodeSpec(texture: TextureSpec(size: source.size(ofPlane: 0), pixelFormat: .rgba16Float))
        let context = context ?? NodeContext(
            hook: .main,
            nativeSize: size,
            scaledSize: size,
            bindings: Dictionary(uniqueKeysWithValues: node.descriptor.bindings.map { ($0, luma) })
        )
        let configured = try node.configure(input: spec, context: context)
        let output = configured.output.texture.size
        let target = try texture(width: output.width, height: output.height)
        try node.prepare(device: device)
        let entries = node.descriptor.bindings.map { _ in
            Metal4NodeBindings.Entry(source: .decoded(0), transform: .identity, multiplier: 1)
        }
        let pass = Metal4NodePass(
            input: input,
            inputTransform: inputTransform,
            output: target,
            uniforms: uniforms.contents(),
            uniformAddress: uniforms.gpuAddress,
            headroom: 1,
            inputMultiplier: 1,
            bindings: Metal4NodeBindings(entries, source: source, resources: nil),
            state: configured.state,
            frameInfo: frameInfo
        )
        guard let residency = try? device.makeResidencySet(descriptor: MTLResidencySetDescriptor()) else { throw RunnerError.texture }
        residency.addAllocations([input, target, uniforms])
        source.forEach { residency.addAllocation($0) }
        residency.commit()
        allocator.reset()
        commandBuffer.beginCommandBuffer(allocator: allocator)
        commandBuffer.useResidencySet(residency)
        if let own = node.residencySet { commandBuffer.useResidencySet(own) }
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw RunnerError.encoder }
        node.encode(encoder, pass: pass)
        encoder.endEncoding()
        commandBuffer.endCommandBuffer()
        queue.commit([commandBuffer])
        submitted += 1
        queue.signalEvent(event, value: submitted)
        guard event.wait(untilSignaledValue: submitted, timeoutMS: 5000) else { throw RunnerError.timedOut }
        var pixels = [SIMD4<Float>](repeating: .zero, count: output.width * output.height)
        pixels.withUnsafeMutableBytes { bytes in
            guard let address = bytes.baseAddress else { return }
            target.getBytes(address, bytesPerRow: output.width * 16, from: MTLRegionMake2D(0, 0, output.width, output.height), mipmapLevel: 0)
        }
        return Image(width: output.width, height: output.height, pixels: pixels)
    }

    private static func lumaSource(device: any MTLDevice) throws -> SourceTextures {
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var created: CVPixelBuffer?
        CVPixelBufferCreate(nil, 4, 4, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attributes as CFDictionary, &created)
        guard let buffer = created, let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() else {
            throw RunnerError.texture
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        for plane in 0..<2 {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { continue }
            memset(base, Int32(plane == 0 ? lumaCode : 128), CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane))
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        guard let textures = SourceTextures.make(surface, of: buffer, device: device, descriptor: SourceTextures.makeDescriptor()) else {
            throw RunnerError.texture
        }
        return textures
    }

    struct Image {
        let width: Int
        let height: Int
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

/// Within `tolerance` in every channel.
func isClose(_ value: SIMD4<Float>, _ expected: SIMD4<Float>, tolerance: Float = 1e-3) -> Bool {
    let difference = abs(value - expected)
    return difference.max() <= tolerance
}
