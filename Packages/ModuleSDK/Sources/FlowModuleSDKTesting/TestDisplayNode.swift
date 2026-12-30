import Darwin
import FlowModuleABI
public import FlowModuleSDK
import FlowModuleSDKAllocationCounter
import Foundation
public import Metal
import Synchronization

/// A `FlowDisplayNode` of runtime `metal4` the module registered, read as Flow reads it: a node, or a sampler, which runs
/// linked into a kernel that calls `flow_sample` as Flow's pass does at 1:1. Its `destroy` runs on the main thread, as in
/// Flow.
public final class TestDisplayNode: @unchecked Sendable {
    // @unchecked Sendable: immutable; the ABI lets the node's functions run on the threads it names.
    public let id: String
    /// What Flow read from the descriptor's JSON.
    public let descriptor: NodeDescriptor
    /// The descriptor's "isSampler": the module registered a `Metal4SamplerNode`.
    public let isSampler: Bool
    private let node: ModuleObject<FlowDisplayNode>
    /// Its runtime interface: a FlowMetal4Node, or a FlowMetal4Sampler if `isSampler`.
    private let metal4: FlowMetal4Node
    private let sampler: FlowMetal4Sampler
    /// Both sides list `display.node.state`.
    private let usesState: Bool
    private let entryArguments: Mutex<[String: PropertyValue]>

    /// Reads `vtable`'s strings and runtime interface, valid only during registration.
    /// - Parameters:
    ///   - metal4Refusal: Why `display.node.metal4` cannot be registered, if it cannot; `samplerRefusal` the same of
    ///     `display.sampler.metal4`.
    ///   - maker: The type whose `make` added the node, released after the node's `destroy`.
    ///   - arguments: Its entry's.
    init(
        id: String,
        vtable: FlowDisplayNode,
        metal4Refusal: ModuleError?,
        samplerRefusal: ModuleError?,
        usesState: Bool,
        lifetime: ModuleLifetime,
        maker: AnyObject? = nil,
        arguments: [String: PropertyValue] = [:]
    ) throws(ModuleError) {
        let json = vtable.descriptor.string
        let descriptor = try NodeDescriptor(id: id, json: json)
        let isSampler = try NodeDescriptor.isSampler(json: json)
        let runtime = vtable.runtime.string
        guard runtime == FLOW_RUNTIME_METAL4 else { throw ModuleError(.incompatible, "runtime \(runtime) is unknown") }
        if let refusal = isSampler ? samplerRefusal : metal4Refusal { throw refusal }
        guard let interface = vtable.runtime_interface else { throw ModuleError(.failed, "FlowDisplayNode.runtime_interface is missing") }
        try require([
            ("configure", vtable.configure != nil), ("set_quality", descriptor.qualityLevels == 1 || vtable.set_quality != nil),
        ], in: "FlowDisplayNode")
        if isSampler {
            metal4 = .empty()
            sampler = FlowMetal4Sampler(reading: interface.assumingMemoryBound(to: FlowMetal4Sampler.self))
            try require([("prepare", sampler.prepare != nil)], in: "FlowMetal4Sampler")
        } else {
            metal4 = FlowMetal4Node(reading: interface.assumingMemoryBound(to: FlowMetal4Node.self))
            sampler = .empty()
            try require([("prepare", metal4.prepare != nil), ("encode", metal4.encode != nil)], in: "FlowMetal4Node")
        }
        self.id = id
        self.descriptor = descriptor
        self.isSampler = isSampler
        node = ModuleObject(vtable, lifetime: lifetime, maker: maker)
        self.usesState = usesState
        entryArguments = Mutex(arguments)
    }

    /// The arguments of the entry whose `TestNodeType.make` made the node, as `make` or a successful `update` got them,
    /// which `render` passes in `NodeContext.arguments`; empty for a registered node.
    public internal(set) var arguments: [String: PropertyValue] {
        get { entryArguments.withLock { $0 } }
        set { entryArguments.withLock { $0 = newValue } }
    }

    /// The module's node, for FlowNodeType.update.
    var ctx: UnsafeMutableRawPointer? { node.vtable.ctx }

    deinit {
        guard pthread_main_np() == 0 else { return }
        let node = node
        DispatchQueue.main.async { withExtendedLifetime(node) {} }
    }

    /// Room for scratch textures Flow gives configure.
    private static let scratchCapacity = 32

    /// As Flow does when the graph compiles, on the main thread. The module's `FlowNodeTextures.state` is in `state`, for
    /// `run`; its `state_release` runs on the main thread once that goes.
    public func configure(input: NodeSpec, context: NodeContext) throws(ModuleError) -> NodeTextures {
        let vtable = node.vtable
        var spec = input.abi
        var output = FlowNodeSpec.empty()
        var scratch = [FlowScratchTexture](repeating: .empty(), count: Self.scratchCapacity)
        return try withUnsafeMutablePointer(to: &output) { output throws(ModuleError) in
            try scratch.withUnsafeMutableBufferPointer { scratch throws(ModuleError) in
                // swiftlint:disable:next force_unwrapping - A non-empty buffer has an address.
                let pointers: [UnsafeMutablePointer<FlowScratchTexture>?] = scratch.indices.map { scratch.baseAddress! + $0 }
                return try pointers.withUnsafeBufferPointer { pointers throws(ModuleError) in
                    var textures = FlowNodeTextures.empty()
                    textures.output = output
                    textures.scratch = pointers.baseAddress
                    textures.scratch_capacity = UInt32(pointers.count)
                    try checked { error in
                        withFlowStr(context.abiJSON) { vtable.configure?(vtable.ctx, &spec, $0, &textures, error) ?? FLOW_ERROR_FAILED }
                    }
                    // Taken before anything can throw: Flow owns it once configure succeeds.
                    let state = usesState ? textures.state.map { TestNodeState($0, release: textures.state_release, node: node) } : nil
                    var configured = try NodeTextures(textures)
                    configured.state = state
                    // Flow leaves such nodes out of the plan.
                    if isSampler, !configured.scratch.isEmpty { throw ModuleError(.failed, "a sampler has no scratch textures") }
                    let format = configured.output.pixelFormat
                    if descriptor.savedTexture == nil, format.channelCount < descriptor.hook.pictureFormat.channelCount {
                        throw ModuleError(.failed, "writes \(format), which lacks channels of the picture at \(descriptor.hook)")
                    }
                    return configured
                }
            }
        }
    }

    public func setQuality(_ level: Int) {
        node.vtable.set_quality?(node.vtable.ctx, Int32(clamping: level))
    }

    /// As Flow does before a pipeline runs the node; a sampler's function, as Flow links it, must be a function of a
    /// library on `device`.
    public func prepare(device: any MTLDevice) throws(ModuleError) {
        if isSampler {
            _ = try samplerFunction(device: device)
        } else {
            let ctx = node.vtable.ctx
            try checked { metal4.prepare?(ctx, device, $0) ?? FLOW_ERROR_FAILED }
        }
    }

    /// A sampler's function from its `prepare`, which Flow links into its pass under `flow_sample`.
    private func samplerFunction(device: any MTLDevice) throws(ModuleError) -> MTL4FunctionDescriptor {
        let ctx = node.vtable.ctx
        var function = FlowMetal4SamplerFunction.empty()
        try checked { sampler.prepare?(ctx, device, &function, $0) ?? FLOW_ERROR_FAILED }
        let name = function.name.string
        guard let library = function.library?.takeUnretainedValue(), !name.isEmpty else {
            throw ModuleError(.failed, "FlowMetal4SamplerFunction has no library or name")
        }
        guard library.device.registryID == device.registryID else { throw ModuleError(.failed, "the library is of another device") }
        guard library.functionNames.contains(name) else { throw ModuleError(.failed, "the library has no function \(name)") }
        let base = MTL4LibraryFunctionDescriptor()
        base.name = name
        base.library = library
        let linked = MTL4SpecializedFunctionDescriptor()
        linked.functionDescriptor = base
        linked.constantValues = function.constants?.takeUnretainedValue() ?? MTLFunctionConstantValues()
        linked.specializedName = "flow_sample"
        return linked
    }

    /// The node's own resources, after `prepare`.
    public var residencySet: (any MTLResidencySet)? {
        isSampler ? sampler.residency_set?(node.vtable.ctx) : metal4.residency_set?(node.vtable.ctx)
    }

    /// Whether this Mac runs Metal 4, which `run` needs; skip GPU tests with `.enabled(if: TestDisplayNode.supportsMetal4)`.
    public static var supportsMetal4: Bool {
        MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) == true
    }

    /// Runs the node's pass once on the GPU, as Flow does for a frame: `prepare` on the system's default device, then
    /// `encode` from `input` to a new shared texture of `textures.output`, with new private textures of
    /// `textures.scratch`, and returns the output once the GPU finished. `output` replaces the new texture, e.g. as a
    /// drawable of another size; `uniforms`, shared, replaces the 256 bytes Flow gives, to read what `encode` wrote; both
    /// on that device. `frameInfo` is the `FlowFrameInfo` Flow passes, of any length. Throws `.incompatible` without
    /// Metal 4.
    public func run(
        input: Metal4NodeTexture,
        textures: NodeTextures,
        bindings: [Metal4NodeTexture] = [],
        output: (any MTLTexture)? = nil,
        uniforms: (any MTLBuffer)? = nil,
        headroom: Double = 1,
        frameInfo: [UInt8] = []
    ) throws(ModuleError) -> any MTLTexture {
        let output = if let output { output } else { try makeTexture(textures.output, on: input.texture.device) }
        try encode(
            input: input, textures: textures, bindings: bindings, output: output, uniforms: uniforms, headroom: headroom, frameInfo: frameInfo
        ) { $0() }
        return output
    }

    /// Heap allocations of one `encode` on the calling thread, which Flow forbids: as `run`, but `encode` runs twice into
    /// one encoder, the first to warm up, and the GPU runs neither. Metal's own allocations count too; its debug layer
    /// (`MTL_DEBUG_LAYER`) allocates in every call, so measure without it. Throws `.failed` while a malloc logger such as
    /// `MallocStackLogging` is installed.
    public func encodeAllocations(
        input: Metal4NodeTexture,
        textures: NodeTextures,
        bindings: [Metal4NodeTexture] = [],
        output: (any MTLTexture)? = nil,
        uniforms: (any MTLBuffer)? = nil
    ) throws(ModuleError) -> Int {
        var allocations: Int?
        let output = if let output { output } else { try makeTexture(textures.output, on: input.texture.device) }
        try encode(input: input, textures: textures, bindings: bindings, output: output, uniforms: uniforms, frames: 0) { encode in
            encode()
            allocations = countAllocations(of: encode)
        }
        guard let allocations else { throw ModuleError(.failed, "another malloc logger is installed") }
        return allocations
    }

    /// Runs the node once on the GPU as Flow does at its hook, and reads its output back: `configure` with `image` as its
    /// input (`r16Float` for luma, `rg16Float` for chroma, else `rgba16Float`, unless `TestImage.storage` says another),
    /// `nativeSize` and `scaledSize` (by default the image's size), `properties`, the node's `arguments`, and an image for
    /// each of `descriptor.bindings`, then `run`. Throws `.failed` if `encode` left a pixel of the output unwritten, and
    /// `.incompatible` without Metal 4.
    ///
    /// ```swift
    /// let output = try host.displayNode("invert")?.render(TestImage(width: 2, height: 1, fill: SIMD4(1, 0, 0, 1)))
    /// ```
    public func render(
        _ image: TestImage,
        properties: [String: PropertyValue] = [:],
        nativeSize: PixelSize? = nil,
        scaledSize: PixelSize? = nil,
        bindings: [String: TestImage] = [:]
    ) throws(ModuleError) -> TestImage {
        let frame = try frame(image, properties: properties, nativeSize: nativeSize, scaledSize: scaledSize, bindings: bindings)
        let spec = frame.textures.output
        let (width, height) = (spec.size.width, spec.size.height)
        let output = try makeTexture(spec, on: frame.input.texture.device)
        // Every bit set is NaN at 16 and 32 bits; 16 bytes a pixel, the most of any format, are a row for each.
        let unwritten = [UInt8](repeating: 0xFF, count: width * height * 16)
        output.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: unwritten, bytesPerRow: width * 16)
        _ = try run(input: frame.input, textures: frame.textures, bindings: frame.bindings, output: output)
        let result = TestImage(output, format: spec.pixelFormat)
        if result.pixels.contains(where: { any($0 .!= $0) }) {
            throw ModuleError(.failed, "encode did not write all of pass.output")
        }
        return result
    }

    /// `encodeAllocations(input:textures:bindings:output:uniforms:)` for the frame `render` runs.
    public func encodeAllocations(
        _ image: TestImage,
        properties: [String: PropertyValue] = [:],
        nativeSize: PixelSize? = nil,
        scaledSize: PixelSize? = nil,
        bindings: [String: TestImage] = [:]
    ) throws(ModuleError) -> Int {
        let frame = try frame(image, properties: properties, nativeSize: nativeSize, scaledSize: scaledSize, bindings: bindings)
        return try encodeAllocations(input: frame.input, textures: frame.textures, bindings: frame.bindings)
    }

    /// GPU time of each of `frames` frames of the node, for a benchmark: the frame `render` runs, encoded into one command
    /// buffer after another, each once the GPU finished the last, with one set of textures; the output is private as
    /// Flow's, and is not read back. Compare the minimum, or the median: the first frames, and those other work on the
    /// GPU slows, take longer, as do all under Metal's validation.
    ///
    /// ```swift
    /// let times = try node.gpuTimes(TestImage(width: 1920, height: 1080), scaledSize: PixelSize(width: 3840, height: 2160), frames: 60)
    /// ```
    public func gpuTimes(
        _ image: TestImage,
        properties: [String: PropertyValue] = [:],
        nativeSize: PixelSize? = nil,
        scaledSize: PixelSize? = nil,
        bindings: [String: TestImage] = [:],
        frames: Int
    ) throws(ModuleError) -> [Duration] {
        let frame = try frame(image, properties: properties, nativeSize: nativeSize, scaledSize: scaledSize, bindings: bindings)
        let output = try makeTexture(frame.textures.output, on: frame.input.texture.device, storage: .private)
        return try encode(input: frame.input, textures: frame.textures, bindings: frame.bindings, output: output, frames: frames) { $0() }
    }

    /// One frame's textures on the default device, and what `configure` returned for them.
    private struct Frame {
        var input: Metal4NodeTexture
        var textures: NodeTextures
        var bindings: [Metal4NodeTexture]
    }

    /// Bindings with fewer channels than the picture.
    private static let planeFormats: [String: TextureFormat] = ["LUMA": .r16Float, "CHROMA": .rg16Float, "CHROMA_SCALED": .rg16Float]

    private func frame(
        _ image: TestImage,
        properties: [String: PropertyValue],
        nativeSize: PixelSize?,
        scaledSize: PixelSize?,
        bindings: [String: TestImage]
    ) throws(ModuleError) -> Frame {
        guard let device = MTLCreateSystemDefaultDevice(), device.supportsFamily(.metal4) else { throw ModuleError(.incompatible, "no Metal 4 GPU") }
        var specs: [String: NodeSpec] = [:]
        var textures: [Metal4NodeTexture] = []
        for name in descriptor.bindings {
            guard let binding = bindings[name] else { throw ModuleError(.failed, "no image for binding \(name)") }
            let format = Self.planeFormats[name] ?? .rgba16Float
            specs[name] = binding.spec(format)
            try textures.append(binding.texture(on: device, format: format))
        }
        let context = NodeContext(
            hook: descriptor.hook, nativeSize: nativeSize ?? image.size, scaledSize: scaledSize ?? image.size,
            properties: properties, bindings: specs, arguments: arguments
        )
        let format = descriptor.hook.pictureFormat
        let input = image.spec(format)
        // E.g. what a node at a plane hook wrote, which Flow merges and converts before `main`.
        guard input.pixelFormat.channelCount >= format.channelCount else {
            throw ModuleError(.failed, "the image is \(input.pixelFormat), which lacks channels of the picture at \(descriptor.hook)")
        }
        let configured = try configure(input: input, context: context)
        return try Frame(input: image.texture(on: device, format: format), textures: configured, bindings: textures)
    }

    /// `prepare`, then calls `body` in a compute encoder for each of `frames`, or once without committing for 0, with a
    /// function that encodes the node's pass once; returns each frame's GPU time.
    @discardableResult
    private func encode(
        input: Metal4NodeTexture,
        textures: NodeTextures,
        bindings: [Metal4NodeTexture],
        output: any MTLTexture,
        uniforms: (any MTLBuffer)? = nil,
        headroom: Double = 1,
        frameInfo: [UInt8] = [],
        frames: Int = 1,
        _ body: (() -> Void) -> Void
    ) throws(ModuleError) -> [Duration] {
        let gpu = try GPUPass(uniforms: uniforms)
        let (ctx, state) = (node.vtable.ctx, (textures.state as? TestNodeState)?.pointer)
        if isSampler {
            let dispatch = try samplerDispatch(input: input.texture, target: output, gpu: gpu)
            let (encode, contents, length) = (sampler.encode, gpu.uniforms.contents(), UInt32(gpu.uniforms.length))
            return try gpu.run(resident: [input.texture, output], residencySet: residencySet, frames: frames) { encoder in
                body { encode?(ctx, contents, length, headroom, state) }
                dispatch(encoder)
            }
        }
        try prepare(device: gpu.device)
        var scratch: [(any MTLTexture)?] = []
        for texture in textures.scratch {
            try scratch.append(gpu.texture(texture))
        }
        let resident = [input.texture, output] + bindings.map(\.texture) + scratch.compactMap(\.self)
        // Filled once, so that a frame allocates nothing of its own.
        let encode = metal4.encode
        return try bindings.map(\.abi).withUnsafeBufferPointer { textures throws(ModuleError) in
            let pointers = textures.indices.map { textures.baseAddress.map(UnsafePointer.init)?.advanced(by: $0) }
            return try pointers.withUnsafeBufferPointer { pointers throws(ModuleError) in
                try scratch.withUnsafeBufferPointer { scratch throws(ModuleError) in
                    try frameInfo.withUnsafeBufferPointer { frameInfo throws(ModuleError) in
                        var pass = FlowMetal4NodePass.empty()
                        pass.input = .passUnretained(input.texture)
                        pass.input_offset_x = input.offset.x
                        pass.input_offset_y = input.offset.y
                        pass.input_multiplier = input.multiplier
                        pass.bindings = pointers.baseAddress
                        pass.binding_count = UInt32(pointers.count)
                        pass.output = .passUnretained(output)
                        pass.uniforms = gpu.uniforms.contents()
                        pass.uniform_address = gpu.uniforms.gpuAddress
                        pass.uniform_length = UInt32(gpu.uniforms.length)
                        pass.headroom = headroom
                        pass.frame_info = UnsafeRawPointer(frameInfo.baseAddress)
                        pass.frame_info_length = UInt32(frameInfo.count)
                        pass.scratch = scratch.baseAddress
                        pass.scratch_count = UInt32(scratch.count)
                        pass.state = state
                        return try gpu.run(resident: resident, residencySet: residencySet, frames: frames) { encoder in
                            body { encode?(ctx, encoder, &pass) }
                        }
                    }
                }
            }
        }
    }
}

extension TestDisplayNode {
    /// Encodes a sampler's pass from `input` to `target`: a kernel that calls the linked function once per output
    /// pixel, at its center, with the uniforms its `encode` wrote.
    private func samplerDispatch(
        input: any MTLTexture,
        target: any MTLTexture,
        gpu: GPUPass
    ) throws(ModuleError) -> (any MTL4ComputeCommandEncoder) -> Void {
        let pipeline = try samplerPipeline(on: gpu.device)
        let descriptor = MTL4ArgumentTableDescriptor()
        descriptor.maxTextureBindCount = 2
        descriptor.maxBufferBindCount = 1
        guard let table = try? gpu.device.makeArgumentTable(descriptor: descriptor) else { throw ModuleError(.failed, "cannot make an argument table") }
        table.setTexture(input.gpuResourceID, index: 0)
        table.setTexture(target.gpuResourceID, index: 1)
        table.setAddress(gpu.uniforms.gpuAddress, index: 0)
        return { encoder in
            encoder.setComputePipelineState(pipeline)
            encoder.setArgumentTable(table)
            encoder.dispatchThreads(
                threadsPerGrid: MTLSize(width: target.width, height: target.height, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1)
            )
        }
    }

    /// A kernel that calls `flow_sample` as Flow's pass does at 1:1, with the sampler's function linked in.
    private func samplerPipeline(on device: any MTLDevice) throws(ModuleError) -> any MTLComputePipelineState {
        let function = try samplerFunction(device: device)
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
        do {
            let kernel = MTL4LibraryFunctionDescriptor()
            kernel.name = "run_sampler"
            kernel.library = try device.makeLibrary(source: source, options: nil)
            let linking = MTL4StaticLinkingDescriptor()
            linking.privateFunctionDescriptors = [function]
            let descriptor = MTL4ComputePipelineDescriptor()
            descriptor.computeFunctionDescriptor = kernel
            descriptor.staticLinkingDescriptor = linking
            return try device.makeCompiler(descriptor: MTL4CompilerDescriptor()).makeComputePipelineState(descriptor: descriptor)
        } catch {
            throw ModuleError(.failed, "cannot link the sampler's function: \(error.localizedDescription)")
        }
    }
}

extension Hook {
    /// Of the picture Flow gives a node there.
    fileprivate var pictureFormat: TextureFormat {
        switch self {
        case .plane(.luma), .planeScaled(.luma), .plane(.alpha), .planeScaled(.alpha): .r16Float
        case .plane(.chroma), .planeScaled(.chroma): .rg16Float
        default: .rgba16Float
        }
    }
}

/// One counter for the process: malloc has one logger.
private let allocationCounting = Mutex(())

/// Heap allocations of `body` on the calling thread; `nil` while another malloc logger is installed.
func countAllocations(of body: () -> Void) -> Int? {
    allocationCounting.withLock { _ in
        guard flow_sdk_allocations_start() == 0 else { return nil }
        body()
        return Int(flow_sdk_allocations_stop())
    }
}

extension Metal4NodeTexture {
    var abi: FlowMetal4NodeTexture {
        var flow = FlowMetal4NodeTexture.empty()
        flow.texture = .passUnretained(texture)
        flow.offset_x = offset.x
        flow.offset_y = offset.y
        flow.multiplier = multiplier
        return flow
    }
}

/// Frames on a queue of their own, a command buffer each, as Flow's.
struct GPUPass {
    /// Bytes of uniforms Flow gives a node.
    static let uniformLength = 256

    let device: any MTLDevice
    let uniforms: any MTLBuffer

    init(uniforms: (any MTLBuffer)?) throws(ModuleError) {
        guard let device = MTLCreateSystemDefaultDevice(), device.supportsFamily(.metal4),
              let uniforms = uniforms ?? device.makeBuffer(length: Self.uniformLength, options: .storageModeShared)
        else { throw ModuleError(.incompatible, "no Metal 4 GPU") }
        self.device = device
        self.uniforms = uniforms
    }

    /// Private, as Flow's.
    func texture(_ scratch: ScratchTexture) throws(ModuleError) -> any MTLTexture {
        try makeTexture(NodeSpec(size: scratch.size, pixelFormat: scratch.format), on: device, storage: .private)
    }

    /// Runs `encode` in one compute encoder for each of `frames`, with `resident` and `residencySet` resident, and waits
    /// for the GPU each time; returns each frame's GPU time. For no frames, encodes one that never runs.
    @discardableResult
    func run(
        resident: [any MTLTexture],
        residencySet: (any MTLResidencySet)?,
        frames: Int,
        _ encode: (any MTL4ComputeCommandEncoder) -> Void
    ) throws(ModuleError) -> [Duration] {
        guard let queue = device.makeMTL4CommandQueue(),
              let allocator = device.makeCommandAllocator(),
              let commandBuffer = device.makeCommandBuffer(),
              let residency = try? device.makeResidencySet(descriptor: MTLResidencySetDescriptor())
        else { throw ModuleError(.failed, "cannot make a command queue") }
        residency.addAllocations(resident + [uniforms])
        residency.commit()
        // Made once: only Metal allocates in a frame.
        let commandBuffers = [commandBuffer]
        let feedback = FrameFeedback()
        let options = MTL4CommitOptions()
        let finish: MTL4CommitFeedbackHandler = { feedback.finish($0) }
        var times: [Duration] = []
        times.reserveCapacity(frames)
        for _ in 0..<max(frames, 1) {
            allocator.reset()
            commandBuffer.beginCommandBuffer(allocator: allocator)
            commandBuffer.useResidencySet(residency)
            if let residencySet { commandBuffer.useResidencySet(residencySet) }
            guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw ModuleError(.failed, "cannot make an encoder") }
            encode(encoder)
            encoder.endEncoding()
            commandBuffer.endCommandBuffer()
            guard frames > 0 else { break }
            // A commit takes the handlers of its options.
            options.addFeedbackHandler(finish)
            queue.commit(commandBuffers, options: options)
            try times.append(feedback.wait())
        }
        return times
    }
}

/// What the GPU reports of the frame it last finished.
private final class FrameFeedback: Sendable {
    private let done = DispatchSemaphore(value: 0)
    private let result = Mutex<(time: Duration, error: String?)>((.zero, nil))

    func finish(_ feedback: any MTL4CommitFeedback) {
        let time = Duration.seconds(feedback.gpuEndTime - feedback.gpuStartTime)
        let error = feedback.error.map(\.localizedDescription)
        result.withLock { $0 = (time, error) }
        done.signal()
    }

    func wait() throws(ModuleError) -> Duration {
        guard done.wait(timeout: .now() + 10) == .success else { throw ModuleError(.failed, "the GPU timed out") }
        let (time, error) = result.withLock(\.self)
        if let error { throw ModuleError(.failed, "the GPU failed: \(error)") }
        return time
    }
}

/// A FlowNodeTextures.state the module returned, as `NodeTextures.state`: as in Flow, its `state_release` runs on the
/// main thread once it goes, before the node's `destroy`.
// @unchecked Sendable: immutable; the module's state is passed only to its node's functions.
final class TestNodeState: @unchecked Sendable {
    let pointer: UnsafeMutableRawPointer
    private let release: Release?

    init(
        _ pointer: UnsafeMutableRawPointer,
        release: (@convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void)?,
        node: ModuleObject<FlowDisplayNode>
    ) {
        self.pointer = pointer
        self.release = release.map { Release(function: $0, state: pointer, node: node) }
    }

    deinit {
        guard let release else { return }
        if pthread_main_np() != 0 { release.run() } else { DispatchQueue.main.async { release.run() } }
    }

    /// Holds the node until `run`, so its `destroy` comes after.
    // @unchecked Sendable: `run` is called once, on the main thread.
    private final class Release: @unchecked Sendable {
        let function: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void
        let state: UnsafeMutableRawPointer
        let node: ModuleObject<FlowDisplayNode>

        init(
            function: @escaping @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void,
            state: UnsafeMutableRawPointer,
            node: ModuleObject<FlowDisplayNode>
        ) {
            self.function = function
            self.state = state
            self.node = node
        }

        func run() {
            function(node.vtable.ctx, state)
        }
    }
}
