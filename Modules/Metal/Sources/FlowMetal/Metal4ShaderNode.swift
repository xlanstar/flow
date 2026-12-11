public import FlowModuleAPI
import FlowShaderABI
public import Metal

/// A Display Graph node `Metal4DisplayRuntime` runs (docs/architecture/rendering.md#displayruntime): its `runtime` is
/// `Metal4DisplayRuntime.runtimeID`, and it dispatches compute work alone in its pass (ADR 17,
/// docs/architecture.md#架構決策).
public protocol Metal4ShaderNode: ShaderNode {
    /// Any thread but Render, possibly concurrently: on the control plane before a pipeline that runs the node is used,
    /// again for each new pipeline, and in the background when the runtime prepares a plan
    /// (`DisplayRuntime.preparePipeline`); so cache pipeline states, thread-safely. Throw to fail the pipeline.
    func prepare(device: any MTLDevice) throws
    /// Render thread, once per frame; must not block or allocate. Sets its own pipeline state and argument table on
    /// `encoder` and dispatches, reading `pass.input` (only with `NodeDescriptor.readsInput`) and writing all of
    /// `pass.output`; the runtime orders it only after the passes before that write what it reads, or read or write what
    /// it writes, its scratch textures included, and rebinds its own state after. Other passes may run meanwhile, so
    /// resources of its own that it writes are its alone, or it waits for the passes before with a dispatch barrier of
    /// its own; between its own dispatches that write and read a texture, scratch or its own, it places barriers.
    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass)
    /// Buffers and textures of its own the GPU reads or writes, made resident for each frame that runs it; `nil` if none.
    var residencySet: (any MTLResidencySet)? { get }
}

extension Metal4ShaderNode {
    public var runtime: RuntimeID { Metal4DisplayRuntime.runtimeID }
    public var residencySet: (any MTLResidencySet)? { nil }
}

/// A sampler (`NodeDescriptor.isSampler`): `Metal4DisplayRuntime` links its function into a built-in pass as the pass's
/// fetch, instead of running it alone in one (docs/architecture/rendering.md#displayruntime). Outside `scale`, its
/// `position` maps 1:1 and ignores the input's offset, which `configure` sees and should pass on in its output's.
public protocol Metal4SamplerNode: ShaderNode {
    /// Any thread but Render, possibly concurrently, when `Metal4ShaderNode.prepare(device:)` is. Its function, of any
    /// name, as `flow_sample` in `Shaders/Include/Flow/FlowShader.h` declares it: a library function, or one
    /// specialized by function constants. The same for the same `functionKey`. Throw to fail the pipeline.
    func prepare(device: any MTLDevice) throws -> MTL4FunctionDescriptor
    /// Render thread, once per frame; must not block or allocate. Writes the function's `uniforms`,
    /// `Metal4NodePass.uniformLength` bytes the GPU reads only for this frame; `headroom` and `state` as
    /// `Metal4NodePass.headroom` and `Metal4NodePass.state`.
    func encode(uniforms: UnsafeMutableRawPointer, headroom: Double, state: (any NodeState)?)
    /// Buffers and textures of its own the GPU reads, made resident for each frame that runs it; `nil` if none.
    var residencySet: (any MTLResidencySet)? { get }
    /// Keys the runtime's pipelines that link the function, so nodes whose `prepare` may differ have different keys;
    /// by default the node's type and id.
    var functionKey: String { get }
}

extension Metal4SamplerNode {
    public var runtime: RuntimeID { Metal4DisplayRuntime.runtimeID }
    public var residencySet: (any MTLResidencySet)? { nil }
    public func encode(uniforms: UnsafeMutableRawPointer, headroom: Double, state: (any NodeState)?) {}
    public var functionKey: String { "\(String(reflecting: type(of: self)))/\(descriptor.id)" }
}

/// One frame of a node's pass: what it reads and writes, and constants for this frame alone.
public struct Metal4NodePass {
    /// Bytes of `uniforms`.
    public static let uniformLength = DisplayEncoder.uniformStride

    /// The picture at its hook; at `plane`, the decoded plane. Without `NodeDescriptor.readsInput`, its memory may hold
    /// another texture of the plan: do not bind it.
    public let input: any MTLTexture
    /// Where `input`'s samples sit relative to the source's (`DisplayTexture.transform`); a `scale` node compensates.
    public let inputTransform: TextureTransform
    /// Scales `input`'s samples to normalized code values (mpv `HOOKED_mul`): above 1 for a decoded plane whose
    /// samples hold fewer bits than its format, else 1.
    public let inputMultiplier: Float
    /// The textures of `NodeDescriptor.bindings`, in its order.
    public let bindings: Metal4NodeBindings
    /// `NodeTextures.scratch`, in its order: private storage, shader read and write, whose contents are undefined when
    /// the pass starts.
    public let scratch: [any MTLTexture]
    /// Its `NodeSpec` size, or the drawable when the node runs last, which may then differ while the window resizes.
    public let output: any MTLTexture
    /// `uniformLength` bytes of shared memory the GPU reads only for this frame, so the node may write them each frame;
    /// bind them at `uniformAddress`.
    public let uniforms: UnsafeMutableRawPointer
    public let uniformAddress: UInt64
    /// The display's current EDR headroom (`VSyncTiming.headroom`): a `tonemap` node without `NodeContext.targetPeak`
    /// maps to it times SDR white.
    public let headroom: Double
    /// The node's `NodeTextures.state` for the plan this pass is of.
    public let state: (any NodeState)?
    /// This frame's `FlowFrameInfo` (`Shaders/Include/Flow/ShaderABI.h`).
    let frameInfo: FlowFrameInfo

    /// Bytes `storeFrameInfo(at:)` writes, a multiple of 16.
    public static let frameInfoLength = MemoryLayout<FlowFrameInfo>.stride

    /// A pass outside a runtime, as tools and tests run a node: its `FlowFrameInfo` holds only `frame`; the sizes,
    /// offset, and `random` are 0, and the transfer is SDR.
    public init(
        input: any MTLTexture,
        inputTransform: TextureTransform = .identity,
        output: any MTLTexture,
        uniforms: UnsafeMutableRawPointer,
        uniformAddress: UInt64,
        headroom: Double = 1,
        inputMultiplier: Float = 1,
        bindings: Metal4NodeBindings = Metal4NodeBindings(),
        scratch: [any MTLTexture] = [],
        state: (any NodeState)? = nil,
        frame: UInt32 = 0
    ) {
        self.init(
            input: input, inputTransform: inputTransform, output: output, uniforms: uniforms, uniformAddress: uniformAddress,
            headroom: headroom, inputMultiplier: inputMultiplier, bindings: bindings, scratch: scratch, state: state,
            frameInfo: FlowFrameInfo(size: .zero, textureOffset: .zero, frame: frame, random: 0, transfer: FLOW_TRANSFER_SDR)
        )
    }

    init(
        input: any MTLTexture,
        inputTransform: TextureTransform,
        output: any MTLTexture,
        uniforms: UnsafeMutableRawPointer,
        uniformAddress: UInt64,
        headroom: Double,
        inputMultiplier: Float,
        bindings: Metal4NodeBindings,
        scratch: [any MTLTexture] = [],
        state: (any NodeState)?,
        frameInfo: FlowFrameInfo
    ) {
        self.input = input
        self.inputTransform = inputTransform
        self.output = output
        self.uniforms = uniforms
        self.uniformAddress = uniformAddress
        self.headroom = headroom
        self.inputMultiplier = inputMultiplier
        self.bindings = bindings
        self.scratch = scratch
        self.state = state
        self.frameInfo = frameInfo
    }

    /// Writes this frame's `FlowFrameInfo` (`Shaders/Include/Flow/ShaderABI.h`), `frameInfoLength` bytes, at `pointer`,
    /// which is 16-byte aligned: what a user shader reads (mpv `frame`, `random`, `input_size`, `target_size`).
    public func storeFrameInfo(at pointer: UnsafeMutableRawPointer) {
        pointer.storeBytes(of: frameInfo, as: FlowFrameInfo.self)
    }
}

/// A texture a node binds (`NodeDescriptor.bindings`, docs/architecture/rendering.md#紋理表).
public struct Metal4NodeTexture {
    public let texture: any MTLTexture
    /// Where its samples sit relative to the source's (`DisplayTexture.transform`).
    public let transform: TextureTransform
    /// Scales its samples to normalized code values (mpv `NAME_mul`), as `Metal4NodePass.inputMultiplier`.
    public let multiplier: Float

    public init(texture: any MTLTexture, transform: TextureTransform = .identity, multiplier: Float = 1) {
        self.texture = texture
        self.transform = transform
        self.multiplier = multiplier
    }
}

/// The textures a node binds in one frame, in the order of `NodeDescriptor.bindings`; the Render thread makes it
/// without allocating.
public struct Metal4NodeBindings: RandomAccessCollection {
    /// Where a binding's texture is.
    enum Source {
        /// A decoded plane of the frame.
        case decoded(Int)
        /// Of `DisplayResources.textures`.
        case table(Int)
    }

    /// What one binding refers to, for every frame of a pipeline.
    struct Entry {
        let source: Source
        let transform: TextureTransform
        let multiplier: Float
    }

    private let entries: [Entry]
    private let source: SourceTextures?
    private let resources: DisplayResources?

    public init() {
        self.init([], source: nil, resources: nil)
    }

    init(_ entries: [Entry], source: SourceTextures?, resources: DisplayResources?) {
        self.entries = entries
        self.source = source
        self.resources = resources
    }

    public var startIndex: Int { entries.startIndex }
    public var endIndex: Int { entries.endIndex }

    public subscript(position: Int) -> Metal4NodeTexture {
        let entry = entries[position]
        // `DisplayEncoder` gives decoded planes with the frame and table textures with the resources.
        let texture: any MTLTexture = switch entry.source {
        case .decoded(let plane):
            source.unsafelyUnwrapped[plane]
        case .table(let index):
            resources.unsafelyUnwrapped.textures[index]
        }
        return Metal4NodeTexture(texture: texture, transform: entry.transform, multiplier: entry.multiplier)
    }
}

/// A plan's node as this runtime's.
enum Metal4Node {
    case shader(any Metal4ShaderNode)
    case sampler(any Metal4SamplerNode)

    var id: String {
        switch self {
        case .shader(let node): node.descriptor.id
        case .sampler(let node): node.descriptor.id
        }
    }
}

/// A plan's node, prepared.
enum RunnableNode {
    case shader(any Metal4ShaderNode)
    case sampler(any Metal4SamplerNode, MTL4FunctionDescriptor)

    var node: Metal4Node {
        switch self {
        case .shader(let node): .shader(node)
        case .sampler(let node, _): .sampler(node)
        }
    }

    /// A sampler's function; `nil` for a shader node.
    var function: MTL4FunctionDescriptor? {
        if case .sampler(_, let function) = self { function } else { nil }
    }

    var residencySet: (any MTLResidencySet)? {
        switch self {
        case .shader(let node): node.residencySet
        case .sampler(let node, _): node.residencySet
        }
    }
}
