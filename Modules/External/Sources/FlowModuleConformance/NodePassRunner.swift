import AllocationCounter
import FlowExternal
import FlowMedia
import FlowMetal
import FlowModuleAPI
import FlowPlayerAPI
import Foundation
import Metal
import Synchronization

/// Encodes node passes as `Metal4DisplayRuntime` does, on a queue of its own, and waits for the GPU; shared with
/// FlowExternalTests.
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

    /// A pass from `input` to `output`, with `bindings`, `scratch`, the node's `state` for the plan, and this frame's
    /// `FlowFrameInfo.frame`.
    func pass(
        input: any MTLTexture,
        output: any MTLTexture,
        inputTransform: TextureTransform = .identity,
        inputMultiplier: Float = 1,
        headroom: Double = 1,
        bindings: Metal4NodeBindings = Metal4NodeBindings(),
        scratch: [any MTLTexture] = [],
        state: (any NodeState)? = nil,
        frame: UInt32 = 0
    ) -> Metal4NodePass {
        Metal4NodePass(
            input: input, inputTransform: inputTransform, output: output, uniforms: uniforms.contents(), uniformAddress: uniforms.gpuAddress,
            headroom: headroom, inputMultiplier: inputMultiplier, bindings: bindings, scratch: scratch, state: state, frame: frame
        )
    }

    /// Runs `encode` in one compute encoder, with `textures` and `residencySet` resident, and waits for the GPU.
    func run(
        textures: [any MTLTexture],
        residencySet: (any MTLResidencySet)? = nil,
        _ encode: (any MTL4ComputeCommandEncoder) -> Void
    ) throws {
        let encoder = try begin(textures: textures, residencySet: residencySet)
        encode(encoder)
        try end(encoder, commits: true)
    }

    /// A kernel that calls `flow_sample` as a pass of `Metal4DisplayRuntime` does at 1:1, once per output pixel at its
    /// center, with `sampler`'s function, prepared on `device`, linked in under that name.
    func samplerPipeline(_ sampler: any Metal4SamplerNode) throws -> any MTLComputePipelineState {
        let function = try sampler.prepare(device: device)
        let source = """
        #include <metal_stdlib>
        using namespace metal;
        [[visible]] float4 flow_sample(texture2d<float> input, float2 position, float2 scale, constant void *uniforms);
        [[kernel]] void run_sampler(texture2d<float> input [[texture(0)]], texture2d<float, access::write> output [[texture(1)]],
                                    constant uchar *uniforms [[buffer(0)]], uint2 pixel [[thread_position_in_grid]]) {
            const float2 size = float2(output.get_width(), output.get_height());
            if (any(float2(pixel) >= size)) { return; }
            const float2 scale = float2(input.get_width(), input.get_height()) / size;
            output.write(flow_sample(input, (float2(pixel) + 0.5f) / size, scale, uniforms), pixel);
        }
        """
        let kernel = MTL4LibraryFunctionDescriptor()
        kernel.name = "run_sampler"
        kernel.library = try device.makeLibrary(source: source, options: nil)
        // As `Metal4Context.linkedSampler`: the name goes on the descriptor that holds the constants.
        let linked: MTL4SpecializedFunctionDescriptor
        if let specialized = function.copy() as? MTL4SpecializedFunctionDescriptor {
            linked = specialized
        } else {
            linked = MTL4SpecializedFunctionDescriptor()
            linked.functionDescriptor = function
        }
        linked.specializedName = "flow_sample"
        let linking = MTL4StaticLinkingDescriptor()
        linking.privateFunctionDescriptors = [linked]
        let descriptor = MTL4ComputePipelineDescriptor()
        descriptor.computeFunctionDescriptor = kernel
        descriptor.staticLinkingDescriptor = linking
        return try device.makeCompiler(descriptor: MTL4CompilerDescriptor()).makeComputePipelineState(descriptor: descriptor)
    }

    /// Encodes `pipeline`, of `samplerPipeline`, from `input` to `output`, with uniforms the sampler's `encode` wrote.
    func dispatchSampler(
        _ pipeline: any MTLComputePipelineState,
        _ encoder: any MTL4ComputeCommandEncoder,
        input: any MTLTexture,
        output: any MTLTexture
    ) throws {
        let descriptor = MTL4ArgumentTableDescriptor()
        descriptor.maxTextureBindCount = 2
        descriptor.maxBufferBindCount = 1
        let table = try device.makeArgumentTable(descriptor: descriptor)
        table.setTexture(input.gpuResourceID, index: 0)
        table.setTexture(output.gpuResourceID, index: 1)
        table.setAddress(uniforms.gpuAddress, index: 0)
        encoder.setComputePipelineState(pipeline)
        encoder.setArgumentTable(table)
        encoder.dispatchThreads(
            threadsPerGrid: MTLSize(width: output.width, height: output.height, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1)
        )
    }

    /// Lets `sampler` write this frame's uniforms with its `state`.
    func encodeUniforms(_ sampler: any Metal4SamplerNode, state: (any NodeState)?) {
        sampler.encode(uniforms: uniforms.contents(), headroom: 1, state: state)
    }

    /// A compute encoder of a new command buffer, with `textures` and `residencySet` resident.
    func begin(textures: [any MTLTexture], residencySet: (any MTLResidencySet)? = nil) throws -> any MTL4ComputeCommandEncoder {
        let residency = try device.makeResidencySet(descriptor: MTLResidencySetDescriptor())
        residency.addAllocations(textures + [uniforms])
        residency.commit()
        allocator.reset()
        commandBuffer.beginCommandBuffer(allocator: allocator)
        commandBuffer.useResidencySet(residency)
        if let residencySet { commandBuffer.useResidencySet(residencySet) }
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

    /// A 64 × 64 picture in the format a node at `hook` reads: a decoded plane has only its channels.
    private static func input(at hook: Hook) -> TextureSpec {
        let format: TextureFormat = switch hook.plane {
        case .luma, .alpha: .r16Float
        case .chroma: .rg16Float
        case .rgb, .xyz, nil: .rgba16Float
        }
        return TextureSpec(size: PixelSize(width: 64, height: 64), pixelFormat: format)
    }

    /// What `node`, of an entry of `arguments` (empty for a registered node), returns at `hook` for `input(at:)` scaled to
    /// 128 × 128, its bindings of the input's spec; `nil` if it fails, by which a node leaves itself out of the plan.
    /// Throws for a return outside the ABI, or an output for which Flow leaves the node out.
    static func configure(_ node: any ShaderNode, hook: Hook, arguments: [String: PropertyValue]) throws -> NodeTextures? {
        let input = NodeSpec(texture: input(at: hook))
        let bindings = Dictionary(node.descriptor.bindings.map { ($0, input) }) { first, _ in first }
        let context = NodeContext(
            hook: hook, nativeSize: input.texture.size, scaledSize: PixelSize(width: 128, height: 128), bindings: bindings, arguments: arguments
        )
        let textures: NodeTextures
        do {
            textures = try node.configure(input: input, context: context)
        } catch NativeModuleError.failed {
            return nil
        }
        if let problem = problem(textures.output, of: node.descriptor, input: input, context: context) {
            throw NodeFrameError("configure returned \(problem)")
        }
        return textures
    }

    /// Why `NodeScheduler` leaves out a node of `descriptor` for `output`, whatever the picture; `nil` if it does not.
    private static func problem(_ output: NodeSpec, of descriptor: NodeDescriptor, input: NodeSpec, context: NodeContext) -> String? {
        guard descriptor.savedTexture == nil else { return nil }
        let (hook, size, format) = (context.hook, output.texture.size, output.texture.pixelFormat)
        if format.channelCount < input.texture.pixelFormat.channelCount {
            return "\(format), which lacks channels of the picture at \(hook)"
        }
        if hook == .scale, size != context.scaledSize {
            return "\(text(size)) at \(hook), not scaledSize, \(text(context.scaledSize))"
        }
        if hook > .scale, size != input.texture.size {
            return "\(text(size)) at \(hook), not its input's \(text(input.texture.size))"
        }
        if hook > .scale || (hook == .scale && descriptor.isSampler), output.transform != .identity { return "an offset at \(hook)" }
        return nil
    }

    private static func text(_ size: PixelSize) -> String { "\(size.width) × \(size.height)" }

    /// Configures `node` as `configure`, prepares it, and encodes a frame as Flow does, with the scratch textures it asks
    /// for, a sampler in a kernel of `samplerPipeline`; throws if the GPU reports an error, the output is left partly
    /// unwritten, or, if `countsAllocations`, a second encode in the same encoder (a sampler's, of its uniforms)
    /// allocates on this thread. Does nothing for a node that leaves itself out.
    func encodeFrame(_ node: any ShaderNode, hook: Hook, arguments: [String: PropertyValue], countsAllocations: Bool) throws {
        guard let textures = try Self.configure(node, hook: hook, arguments: arguments) else { return }
        let shader = node as? any Metal4ShaderNode
        let sampler = node as? any Metal4SamplerNode
        let samplerState = try sampler.map(samplerPipeline)
        try shader?.prepare(device: device)
        let residencySet = shader?.residencySet ?? sampler?.residencySet
        let input = try texture(Self.input(at: hook), fill: Float16(0.5).bitPattern)
        let spec = textures.output.texture
        // NaN, which a shader that writes the pixel replaces.
        let output = try texture(spec, fill: 0xFFFF)
        let scratch = try textures.scratch.map { scratch in
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: Self.pixelFormat(scratch.format), width: scratch.size.width, height: scratch.size.height, mipmapped: false
            )
            descriptor.usage = [.shaderRead, .shaderWrite]
            descriptor.storageMode = .private
            guard let texture = device.makeTexture(descriptor: descriptor) else { throw RunnerError.texture }
            return texture
        }
        let pass = pass(input: input, output: output, scratch: scratch, state: textures.state)

        var encoder = try begin(textures: [input, output] + scratch, residencySet: residencySet)
        if let sampler, let samplerState {
            encodeUniforms(sampler, state: textures.state)
            try dispatchSampler(samplerState, encoder, input: input, output: output)
        } else {
            shader?.encode(encoder, pass: pass)
        }
        let error = Mutex<String?>(nil)
        let done = DispatchSemaphore(value: 0)
        let options = MTL4CommitOptions()
        options.addFeedbackHandler { feedback in
            error.withLock { $0 = feedback.error.map { String(describing: $0) } }
            done.signal()
        }
        encoder.endEncoding()
        commandBuffer.endCommandBuffer()
        queue.commit([commandBuffer], options: options)
        guard done.wait(timeout: .now() + 5) == .success else { throw RunnerError.timedOut }
        if let error = error.withLock({ $0 }) { throw NodeFrameError("the GPU failed: \(error)") }
        if holdsNaN(output, spec) { throw NodeFrameError("encode did not write all of pass.output") }

        guard countsAllocations else { return }
        encoder = try begin(textures: [input, output] + scratch, residencySet: residencySet)
        // Metal allocates at an encoder's first barrier, which in Flow's encoder passes before the node may have set,
        // as `TestDisplayNode.encodeAllocations` warms up.
        let encode = {
            if let sampler { self.encodeUniforms(sampler, state: textures.state) } else { shader?.encode(encoder, pass: pass) }
        }
        encode()
        guard flow_test_allocations_start() == 0 else {
            try end(encoder, commits: false)
            throw NodeFrameError("cannot count encode's allocations: another malloc logger is installed, e.g. by MallocStackLogging")
        }
        encode()
        let allocations = flow_test_allocations_stop()
        try end(encoder, commits: false)
        if allocations > 0 { throw NodeFrameError("encode allocated \(allocations) times on the Render thread, which must not allocate") }
    }

    /// A shared texture whose every two bytes are `fill`: a `Float16`, or NaN in any format with every bit set.
    private func texture(_ spec: TextureSpec, fill: UInt16) throws -> any MTLTexture {
        let (width, height) = (spec.size.width, spec.size.height)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: Self.pixelFormat(spec.pixelFormat), width: width, height: height, mipmapped: false
        )
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw RunnerError.texture }
        let values = [UInt16](repeating: fill, count: spec.size.area * spec.pixelFormat.bytesPerPixel / 2)
        texture.replace(
            region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: values, bytesPerRow: width * spec.pixelFormat.bytesPerPixel
        )
        return texture
    }

    /// Whether `texture`, of `spec`, still holds NaN.
    private func holdsNaN(_ texture: any MTLTexture, _ spec: TextureSpec) -> Bool {
        func holdsNaN<Channel: BinaryFloatingPoint>(_: Channel.Type) -> Bool {
            var values = [Channel](repeating: 0, count: spec.size.area * spec.pixelFormat.bytesPerPixel / MemoryLayout<Channel>.size)
            values.withUnsafeMutableBytes { bytes in
                guard let address = bytes.baseAddress else { return }
                texture.getBytes(
                    address, bytesPerRow: spec.size.width * spec.pixelFormat.bytesPerPixel,
                    from: MTLRegionMake2D(0, 0, spec.size.width, spec.size.height), mipmapLevel: 0
                )
            }
            return values.contains(where: \.isNaN)
        }
        return switch spec.pixelFormat {
        case .r16Float, .rg16Float, .rgba16Float: holdsNaN(Float16.self)
        case .r32Float, .rg32Float, .rgba32Float: holdsNaN(Float.self)
        }
    }

    private static func pixelFormat(_ format: TextureFormat) -> MTLPixelFormat {
        switch format {
        case .r16Float: .r16Float
        case .rg16Float: .rg16Float
        case .rgba16Float: .rgba16Float
        case .r32Float: .r32Float
        case .rg32Float: .rg32Float
        case .rgba32Float: .rgba32Float
        }
    }

    enum RunnerError: Error {
        case noMetal4
        case texture
        case encoder
        case timedOut
    }
}

/// Why a node's frame failed.
struct NodeFrameError: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}
