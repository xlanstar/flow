package import FlowModuleABI
public import Metal

// Display Graph nodes (docs/architecture/rendering.md#hook-points), as flow_module.h's FlowDisplayNode carries them.

/// A plane of the decoded picture, by the kind of samples it holds (mpv `LUMA`, `CHROMA`, `ALPHA`, `RGB`, `XYZ`).
public enum VideoPlane: String, Sendable, Hashable, CaseIterable {
    case luma
    /// Cb and Cr in one texture.
    case chroma
    case alpha
    case rgb
    case xyz
}

/// Where in the display pipeline a node runs (mpv's hooks, docs/architecture/rendering.md#hook-points); the picture
/// at it is the node's input.
public enum Hook: Sendable, Hashable {
    /// One decoded plane.
    case plane(VideoPlane)
    /// One plane at luma size, after chroma upsampling: only `.chroma` and `.alpha`.
    case planeScaled(VideoPlane)
    case native
    case main
    case linear
    case sigmoid
    /// mpv `PREKERNEL`: right before the scaler, in its light.
    case preKernel
    /// The scaler: at most one node runs here, and writes `NodeContext.scaledSize`.
    case scale
    /// mpv `POSTKERNEL`: right after the scaler, at the output size.
    case postKernel
    case scaled
    case tonemap
    case output
    case overlay
    case dither
}

public enum NodeColorSpace: String, Sendable, Hashable, CaseIterable {
    case yCbCr
    case nonlinearRGB
    case linearRGB
}

/// Format of a texture a node reads, writes, or has as scratch. Metal reads a channel the format lacks as 0, and a
/// missing alpha as 1.
public enum TextureFormat: Sendable, Hashable, CaseIterable {
    case r16Float
    case rg16Float
    case rgba16Float
    case r32Float
    case rg32Float
    case rgba32Float

    public var metal: MTLPixelFormat {
        switch self {
        case .r16Float: .r16Float
        case .rg16Float: .rg16Float
        case .rgba16Float: .rgba16Float
        case .r32Float: .r32Float
        case .rg32Float: .rg32Float
        case .rgba32Float: .rgba32Float
        }
    }

    package var channelCount: Int {
        switch self {
        case .r16Float, .r32Float: 1
        case .rg16Float, .rg32Float: 2
        case .rgba16Float, .rgba32Float: 4
        }
    }
}

/// What a node is and where it runs; constant. Textures are named as in mpv (`MAIN`, `NATIVE`, `LUMA`, …,
/// docs/architecture/rendering.md#紋理表), or as a node saved them; names are shared by every node, the user's shaders'
/// too.
public struct NodeDescriptor: Sendable, Hashable {
    /// Unique among the module's nodes; names the node in Flow's statistics.
    public var id: String
    public var hook: Hook
    /// Each output pixel depends only on the same input pixel, at the same size.
    public var isPointwise: Bool
    /// `false` for a node that reads only `bindings`; its input may then hold another texture.
    public var readsInput: Bool
    /// The color space it needs; `nil` takes whatever its hook has. A hook in another space leaves the node out.
    public var colorSpace: NodeColorSpace?
    /// Number of quality levels (`ShaderNode.setQuality(_:)`).
    public var qualityLevels: Int
    /// Properties `configure` reads from `NodeContext.properties`; Flow configures again when one changes.
    public var properties: [String]
    /// Textures it reads besides its input (mpv `BIND`), in `Metal4NodePass.bindings`' order; Flow leaves the node out
    /// while one is not available.
    public var bindings: [String]
    /// Writes its output under this name for later nodes to bind (mpv `SAVE`), leaving the picture at its hook as it
    /// was, at any size; `nil` replaces the picture.
    public var savedTexture: String?

    public init(
        id: String,
        hook: Hook,
        isPointwise: Bool = false,
        readsInput: Bool = true,
        colorSpace: NodeColorSpace? = nil,
        qualityLevels: Int = 1,
        properties: [String] = [],
        bindings: [String] = [],
        savedTexture: String? = nil
    ) {
        self.id = id
        self.hook = hook
        self.isPointwise = isPointwise
        self.readsInput = readsInput
        self.colorSpace = colorSpace
        self.qualityLevels = qualityLevels
        self.properties = properties
        self.bindings = bindings
        self.savedTexture = savedTexture
    }
}

/// A node's input or output texture.
public struct NodeSpec: Sendable, Hashable {
    public var size: PixelSize
    /// One channel for a decoded luma plane, two for chroma.
    public var pixelFormat: TextureFormat
    /// Where its samples sit relative to the source's, as a fraction of the picture (mpv `NAME_off` in texels).
    public var offset: SIMD2<Double>

    public init(size: PixelSize, pixelFormat: TextureFormat, offset: SIMD2<Double> = .zero) {
        self.size = size
        self.pixelFormat = pixelFormat
        self.offset = offset
    }
}

/// What a node's pass writes, and what it reads in one plan (`ShaderNode.configure`).
public struct NodeTextures: Sendable, Hashable {
    /// Its format holds every channel of the picture at the hook, or Flow leaves the node out: `r16Float` is enough for
    /// luma, `rg16Float` for chroma. With `NodeDescriptor.savedTexture`, any.
    public var output: NodeSpec
    /// Textures Flow makes for the pass alone, e.g. between its dispatches (`Metal4NodePass.scratch`).
    public var scratch: [ScratchTexture]
    /// What `encode` reads in this plan (`Metal4NodePass.state`), e.g. values from `NodeContext`; `nil` for none. Flow
    /// releases it on the main thread once the GPU finished the plan's frames. Needs `.displayNodeState`.
    public var state: (any NodeState)?

    public init(output: NodeSpec, scratch: [ScratchTexture] = [], state: (any NodeState)? = nil) {
        self.output = output
        self.scratch = scratch
        self.state = state
    }

    /// The same state by identity.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.output == rhs.output && lhs.scratch == rhs.scratch && lhs.state === rhs.state
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(output)
        hasher.combine(scratch)
        hasher.combine(state.map(ObjectIdentifier.init))
    }
}

/// A node's state for one plan (`NodeTextures.state`); an object, so `encode` reads it without copying.
public typealias NodeState = AnyObject & Sendable

/// A texture of a node's own within its pass: private, shader read and write. Its memory holds other textures outside
/// the pass, so its contents are undefined when the pass starts.
public struct ScratchTexture: Sendable, Hashable {
    public var size: PixelSize
    public var format: TextureFormat

    public init(size: PixelSize, format: TextureFormat) {
        self.size = size
        self.format = format
    }
}

/// A Property's value as JSON, as MCP shows it (docs/mcp.md#播放狀態): times in seconds, sizes `{width, height}`.
public enum PropertyValue: Sendable, Hashable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([Self])
    case object([String: Self])

    /// A number as `Double`, an `int` too.
    public var double: Double? {
        switch self {
        case .int(let value): Double(value)
        case .double(let value): value
        default: nil
        }
    }
}

/// What `ShaderNode.configure` knows of the graph.
public struct NodeContext: Sendable, Hashable {
    public var hook: Hook
    /// Size of `NATIVE`, without binding it, which would make Flow merge the planes into a texture each frame: that of
    /// the picture the Display Graph gets, which a Frame Graph node may have resized, unless a node before this one at
    /// `plane(luma)` or `native` resized it. At a plane hook, luma's size so far. The size before those nodes is each
    /// frame's `FlowFrameInfo.size`.
    public var nativeSize: PixelSize
    /// The video's size in the output, in the stored picture's orientation: what `scale` resamples to.
    public var scaledSize: PixelSize
    /// Values of `NodeDescriptor.properties`; a Property not registered is missing.
    public var properties: [String: PropertyValue]
    /// At `tonemap`: the brightest light of the picture in cd/m²; `nil` elsewhere.
    public var sourcePeak: Double?
    /// At `tonemap`: the target peak in cd/m²; `nil` for `Metal4NodePass.headroom` times SDR white.
    public var targetPeak: Double?
    /// The textures of `NodeDescriptor.bindings`, by name.
    public var bindings: [String: NodeSpec]
    /// The arguments of the entry whose `NodeType.make` made the node, as `make` or `update` got them; empty for a
    /// registered node.
    public var arguments: [String: PropertyValue]

    public init(
        hook: Hook,
        nativeSize: PixelSize,
        scaledSize: PixelSize,
        properties: [String: PropertyValue] = [:],
        sourcePeak: Double? = nil,
        targetPeak: Double? = nil,
        bindings: [String: NodeSpec] = [:],
        arguments: [String: PropertyValue] = [:]
    ) {
        self.hook = hook
        self.nativeSize = nativeSize
        self.scaledSize = scaledSize
        self.properties = properties
        self.sourcePeak = sourcePeak
        self.targetPeak = targetPeak
        self.bindings = bindings
        self.arguments = arguments
    }
}

/// A node a module gives Flow: a `ShaderNode` of the Display Graph or a `FilterNode` of the Frame Graph, run by the
/// runtime its protocol names.
public protocol RenderNode: AnyObject, Sendable {}

/// A Display Graph node: one pass of GPU work at its hook, run by the runtime its protocol names. A pass of several
/// dispatches is one node, its intermediate textures scratch textures; nodes at other hooks share textures by
/// `savedTexture` and `bindings`.
public protocol ShaderNode: RenderNode {
    /// Read once, at registration.
    var descriptor: NodeDescriptor { get }
    /// Main thread, each time the graph compiles, possibly while the Render thread encodes the node for an earlier plan:
    /// the output for `input`, e.g. twice its size to upscale (at `scale`, only `scaledSize`; after it, only the input's
    /// size, without an offset), the scratch textures its pass uses, and in `state` what `encode` reads in this plan,
    /// rather than in the node the plans share. Throw to leave the node out of this plan, e.g. when `context.scaledSize`
    /// needs no upscaling; check here what needs no device, such as the shader library in
    /// `ModuleHost.resourcesDirectory()`. `prepare` must not depend on it: `flow-module test` also prepares a node left
    /// out.
    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures
    /// Render thread, between two frames: the level to run at, 0 the highest, below `descriptor.qualityLevels`; levels
    /// keep the output. Must not block or allocate.
    func setQuality(_ level: Int)
}

extension ShaderNode {
    public func setQuality(_ level: Int) {}
}

/// A node Flow's Metal 4 runtime (`metal4`) runs alone in its pass (`ComponentRegistry.register(_:)`, capabilities
/// `.displayNode` and `.displayNodeMetal4`). Flow releases it on the main thread, after the module was deactivated and
/// the GPU finished every frame that ran it; until then it may be called after `deactivate`.
public protocol Metal4ShaderNode: ShaderNode {
    /// Any thread but Render, possibly concurrently, before a pipeline runs the node and again for each new one: make
    /// and cache pipeline states for `device`, thread-safely. Throw to leave the node out of later plans.
    func prepare(device: any MTLDevice) throws
    /// Render thread, once per frame; must not block or allocate. Sets its own pipeline state and argument table on
    /// `encoder`, dispatches, reads `pass.input` (only with `readsInput`) and writes all of `pass.output`. Flow orders the
    /// pass after those that write what it reads, or read or write what it writes, among the plan's textures and its
    /// scratch textures; other passes may run meanwhile, so a resource of its own that several of its dispatches write
    /// needs a barrier of its own, as does a dispatch that reads what an earlier one wrote. `configure` may run meanwhile
    /// on the main thread, for another plan: read this plan's values from `pass.state`.
    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass)
    /// Main thread, after `prepare`: buffers and textures of its own the GPU uses, made resident for each frame that
    /// runs the node; valid until the node is released. `nil` if none.
    var residencySet: (any MTLResidencySet)? { get }
}

extension Metal4ShaderNode {
    public var residencySet: (any MTLResidencySet)? { nil }
}

/// A sampler Flow's Metal 4 runtime (`metal4`) links into a pass of its own as the pass's fetch, instead of running it
/// alone in one (`ComponentRegistry.register(_:)`, capabilities `.displayNode` and `.displaySamplerMetal4`): at `scale`
/// the scaler, elsewhere sampling its input 1:1; the steps after it join that pass. It has no scratch textures,
/// `bindings`, or `savedTexture`. Released as a `Metal4ShaderNode`.
public protocol Metal4SamplerNode: ShaderNode {
    /// Any thread but Render, possibly concurrently, before a pipeline runs the node and again for each new one: its
    /// function on `device`, with the signature of `flow_sample` in the SDK's `Shaders/Include/Flow/FlowShader.h`, which
    /// `FLOW_SAMPLER(name)` checks. The same objects each time: Flow keys its pipelines by the node's id and its entry's
    /// arguments, and the SDK keeps each new function until the node is released. Throw to leave the node out of later
    /// plans.
    func prepare(device: any MTLDevice) throws -> Metal4SamplerFunction
    /// Render thread, once per frame; must not block or allocate. Writes the function's `uniforms` for this frame.
    /// `configure` may run meanwhile on the main thread, for another plan: read this plan's values from `pass.state`.
    func encode(_ pass: Metal4SamplerPass)
    /// As `Metal4ShaderNode.residencySet`: resources of its own the function reads.
    var residencySet: (any MTLResidencySet)? { get }
}

extension Metal4SamplerNode {
    public func encode(_ pass: Metal4SamplerPass) {}
    public var residencySet: (any MTLResidencySet)? { nil }
}

/// A `[[visible]]` function of a library, which Flow links into its pass as `flow_sample`.
public struct Metal4SamplerFunction {
    public var library: any MTLLibrary
    public var name: String
    /// Specializes the function; `nil` for none.
    public var constants: MTLFunctionConstantValues?

    public init(library: any MTLLibrary, name: String, constants: MTLFunctionConstantValues? = nil) {
        self.library = library
        self.name = name
        self.constants = constants
    }
}

/// One frame of a sampler's pass; valid only during `Metal4SamplerNode.encode`.
public struct Metal4SamplerPass {
    /// `uniformLength` bytes of shared memory the GPU reads only for this frame: the function's `uniforms`.
    public let uniforms: UnsafeMutableRawPointer
    public let uniformLength: Int
    /// As `Metal4NodePass.headroom`.
    public let headroom: Double
    /// `NodeTextures.state` of the plan this pass is of; `nil` for none, or without `.displayNodeState`.
    public let state: (any NodeState)?

    package init(uniforms: UnsafeMutableRawPointer, uniformLength: Int, headroom: Double, state: UnsafeMutableRawPointer?) {
        self.uniforms = uniforms
        self.uniformLength = uniformLength
        self.headroom = headroom
        self.state = state.map { NodeStateBox.state(at: $0) }
    }

    /// Writes `value` into `uniforms` at `offset`, a multiple of its alignment, as the shader's struct lays it out.
    public func storeUniform<T: BitwiseCopyable>(_ value: T, at offset: Int) {
        precondition(offset >= 0 && offset <= uniformLength - MemoryLayout<T>.size, "uniform past uniformLength")
        precondition(offset % MemoryLayout<T>.alignment == 0, "uniform offset not aligned")
        uniforms.storeBytes(of: value, toByteOffset: offset, as: T.self)
    }
}

/// A texture a node binds.
public struct Metal4NodeTexture {
    public var texture: any MTLTexture
    /// Where its samples sit relative to the source's (`NodeSpec.offset`).
    public var offset: SIMD2<Double>
    /// Scales its samples to normalized code values (mpv `NAME_mul`): above 1 for a decoded plane whose samples hold
    /// fewer bits than its format, else 1.
    public var multiplier: Float

    public init(texture: any MTLTexture, offset: SIMD2<Double> = .zero, multiplier: Float = 1) {
        self.texture = texture
        self.offset = offset
        self.multiplier = multiplier
    }
}

/// The textures of `NodeDescriptor.bindings` in one frame, in its order, read by index; not a `Collection`, whose
/// generic members such as `first` and `for … in` may allocate in debug builds.
public struct Metal4NodeBindings {
    private let list: UnsafePointer<UnsafePointer<FlowMetal4NodeTexture>?>?
    public let count: Int

    package init(_ list: UnsafePointer<UnsafePointer<FlowMetal4NodeTexture>?>?, count: Int) {
        self.list = list
        self.count = list == nil ? 0 : count
    }

    public subscript(index: Int) -> Metal4NodeTexture {
        precondition(index >= 0 && index < count, "binding index out of range")
        // swiftlint:disable:next force_unwrapping - Flow passes `count` textures.
        let texture = FlowMetal4NodeTexture(reading: list.unsafelyUnwrapped[index]!)
        return Metal4NodeTexture(
            texture: texture.texture.takeUnretainedValue(),
            offset: SIMD2(texture.offset_x, texture.offset_y),
            multiplier: texture.multiplier
        )
    }
}

/// `NodeTextures.scratch` in one frame, in its order, read by index; not a `Collection`, as `Metal4NodeBindings`. An
/// older plan may still encode after `configure` asked for other textures: check `count`.
public struct Metal4ScratchTextures {
    private let list: UnsafePointer<(any MTLTexture)?>?
    public let count: Int

    package init(_ list: UnsafePointer<(any MTLTexture)?>?, count: Int) {
        self.list = list
        self.count = list == nil ? 0 : count
    }

    public subscript(index: Int) -> any MTLTexture {
        precondition(index >= 0 && index < count, "scratch index out of range")
        // swiftlint:disable:next force_unwrapping - Flow passes `count` textures.
        return list.unsafelyUnwrapped[index]!
    }
}

/// One frame of a node's pass; valid only during `Metal4ShaderNode.encode`.
public struct Metal4NodePass {
    /// Bytes of `FlowFrameInfo` in this SDK's `Shaders/Include/Flow/ShaderABI.h`: what `storeFrameInfo(at:)` writes.
    public static let frameInfoLength = 48
    /// `FlowFrameInfo`'s alignment: that of its `float4`.
    private static let frameInfoAlignment = 16

    /// The picture at its hook. Without `NodeDescriptor.readsInput`, its memory may hold another texture: do not bind it.
    public let input: Metal4NodeTexture
    /// The textures of `NodeDescriptor.bindings`, in its order.
    public let bindings: Metal4NodeBindings
    /// The textures of `NodeTextures.scratch`, in its order.
    public let scratch: Metal4ScratchTextures
    /// Its `NodeSpec` size, or the drawable when the node runs last, which may then differ while the window resizes.
    public let output: any MTLTexture
    /// `uniformLength` bytes of shared memory the GPU reads only for this frame; bind them at `uniformAddress`.
    public let uniforms: UnsafeMutableRawPointer
    public let uniformAddress: UInt64
    public let uniformLength: Int
    /// The display's EDR headroom: a `tonemap` node without `NodeContext.targetPeak` maps to it times SDR white.
    public let headroom: Double
    /// `NodeTextures.state` of the plan this pass is of; `nil` for none, or without `.displayNodeState`.
    public let state: (any NodeState)?
    /// Flow's FlowFrameInfo, and its length.
    private let frameInfo: UnsafeRawPointer?
    private let givenFrameInfoLength: Int

    package init(_ pass: FlowMetal4NodePass) {
        input = Metal4NodeTexture(
            texture: pass.input.takeUnretainedValue(),
            offset: SIMD2(pass.input_offset_x, pass.input_offset_y),
            multiplier: pass.input_multiplier
        )
        bindings = Metal4NodeBindings(pass.bindings, count: Int(pass.binding_count))
        scratch = Metal4ScratchTextures(pass.scratch, count: Int(pass.scratch_count))
        output = pass.output.takeUnretainedValue()
        // swiftlint:disable:next force_unwrapping - Flow passes uniforms with every pass.
        uniforms = pass.uniforms!
        uniformAddress = pass.uniform_address
        uniformLength = Int(pass.uniform_length)
        headroom = pass.headroom
        state = pass.state.map { NodeStateBox.state(at: $0) }
        frameInfo = pass.frame_info
        givenFrameInfoLength = pass.frame_info == nil ? 0 : Int(pass.frame_info_length)
    }

    /// Writes this frame's `FlowFrameInfo` (`flow::FlowFrameInfo` in `Shaders/Include/Flow/ShaderABI.h`),
    /// `frameInfoLength` bytes, into `uniforms` at `offset`, a multiple of 16: what Flow gave, zero past it when Flow is
    /// older than the SDK.
    public func storeFrameInfo(at offset: Int = 0) {
        checkUniform(at: offset, length: Self.frameInfoLength, alignment: Self.frameInfoAlignment)
        let pointer = uniforms + offset
        let count = min(givenFrameInfoLength, Self.frameInfoLength)
        if let frameInfo, count > 0 { pointer.copyMemory(from: frameInfo, byteCount: count) }
        (pointer + count).initializeMemory(as: UInt8.self, repeating: 0, count: Self.frameInfoLength - count)
    }

    /// Writes `value` into `uniforms` at `offset`, a multiple of its alignment, as the shader's struct lays it out.
    public func storeUniform<T: BitwiseCopyable>(_ value: T, at offset: Int) {
        checkUniform(at: offset, length: MemoryLayout<T>.size, alignment: MemoryLayout<T>.alignment)
        uniforms.storeBytes(of: value, toByteOffset: offset, as: T.self)
    }

    private func checkUniform(at offset: Int, length: Int, alignment: Int) {
        precondition(offset >= 0 && offset <= uniformLength - length, "uniform past uniformLength")
        precondition(offset % alignment == 0, "uniform offset not aligned")
    }
}

// MARK: ABI

extension FlowNodeSpec: ABIStruct {}
extension FlowScratchTexture: ABIStruct {}
extension FlowNodeTextures: ABIStruct {}
extension FlowDisplayNode: ABIStruct {}
extension FlowDisplayNode: ModuleVTable {}
extension FlowMetal4Node: ABIStruct {}
extension FlowMetal4NodeTexture: ABIStruct {}
extension FlowMetal4NodePass: ABIStruct {}
extension FlowMetal4SamplerFunction: ABIStruct {}
extension FlowMetal4Sampler: ABIStruct {}
extension FlowNodeSink: ABIStruct {}
extension FlowNodeType: ABIStruct {}
extension FlowNodeType: ModuleVTable {}

extension Hook {
    /// Names in flow_module.h.
    package static let names: [(name: String, hook: Hook)] = [
        ("plane(luma)", .plane(.luma)), ("plane(chroma)", .plane(.chroma)), ("plane(alpha)", .plane(.alpha)),
        ("plane(rgb)", .plane(.rgb)), ("plane(xyz)", .plane(.xyz)), ("plane-scaled(chroma)", .planeScaled(.chroma)),
        ("plane-scaled(alpha)", .planeScaled(.alpha)), ("native", .native), ("main", .main), ("linear", .linear),
        ("sigmoid", .sigmoid), ("pre-kernel", .preKernel), ("scale", .scale), ("post-kernel", .postKernel),
        ("scaled", .scaled), ("tonemap", .tonemap), ("output", .output), ("overlay", .overlay), ("dither", .dither),
    ]

    /// Its name in flow_module.h; `nil` for a hook Flow does not run nodes at, e.g. `planeScaled(.luma)`.
    package var abiName: String? {
        Self.names.first { $0.hook == self }?.name
    }

    package init?(abiName: String) {
        guard let hook = Self.names.first(where: { $0.name == abiName })?.hook else { return nil }
        self = hook
    }
}

extension TextureFormat {
    /// FLOW_TEXTURE_FORMAT_*.
    package var abiCode: Int32 {
        switch self {
        case .r16Float: FLOW_TEXTURE_FORMAT_R16F
        case .rg16Float: FLOW_TEXTURE_FORMAT_RG16F
        case .rgba16Float: FLOW_TEXTURE_FORMAT_RGBA16F
        case .r32Float: FLOW_TEXTURE_FORMAT_R32F
        case .rg32Float: FLOW_TEXTURE_FORMAT_RG32F
        case .rgba32Float: FLOW_TEXTURE_FORMAT_RGBA32F
        }
    }

    package init?(abiCode: Int32) {
        guard let format = Self.allCases.first(where: { $0.abiCode == abiCode }) else { return nil }
        self = format
    }
}

extension ScratchTexture {
    package init(_ texture: FlowScratchTexture) throws(ModuleError) {
        guard texture.width > 0, texture.height > 0 else { throw ModuleError(.failed, "scratch size \(texture.width) × \(texture.height)") }
        guard let format = TextureFormat(abiCode: texture.format) else { throw ModuleError(.failed, "scratch format \(texture.format)") }
        self.init(size: PixelSize(width: Int(texture.width), height: Int(texture.height)), format: format)
    }

    package var abi: FlowScratchTexture {
        var texture = FlowScratchTexture.empty()
        texture.width = Int32(clamping: size.width)
        texture.height = Int32(clamping: size.height)
        texture.format = format.abiCode
        return texture
    }
}

/// `NodeTextures.state` as FlowNodeTextures.state: retained until Flow's `state_release`.
package final class NodeStateBox {
    let state: any NodeState

    private init(_ state: any NodeState) {
        self.state = state
    }

    /// A retained box of `state`, and the function that releases it.
    package static func retain(_ state: any NodeState)
        -> (UnsafeMutableRawPointer, @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void) {
        (Unmanaged.passRetained(NodeStateBox(state)).toOpaque(), { _, box in
            guard let box else { return }
            Unmanaged<NodeStateBox>.fromOpaque(box).release()
        })
    }

    /// The state in the box at `pointer`, which Flow holds; allocates nothing.
    package static func state(at pointer: UnsafeMutableRawPointer) -> any NodeState {
        Unmanaged<NodeStateBox>.fromOpaque(pointer).takeUnretainedValue().state
    }
}

extension NodeTextures {
    /// Fills `textures` as configure does, `state` too if `passesState`; throws for more scratch textures than it has
    /// room for.
    package func write(to textures: UnsafeMutablePointer<FlowNodeTextures>, passesState: Bool) throws(ModuleError) {
        var flow = FlowNodeTextures(reading: textures)
        guard scratch.count <= Int(flow.scratch_capacity) else {
            throw ModuleError(.failed, "\(scratch.count) scratch textures, Flow takes \(flow.scratch_capacity)")
        }
        guard let output = flow.output else { throw ModuleError(.failed, "no output") }
        self.output.abi.write(to: output)
        for (index, texture) in scratch.enumerated() {
            guard let slot = flow.scratch.flatMap({ $0[index] }) else { throw ModuleError(.failed, "no scratch texture \(index)") }
            texture.abi.write(to: slot)
        }
        flow.scratch_count = UInt32(scratch.count)
        // Last, after every check: Flow releases the state only once configure succeeds.
        let room = MemoryLayout<FlowNodeTextures>.offset(of: \.state_release).map { $0 + MemoryLayout<UnsafeRawPointer>.size } ?? .max
        if passesState, let state, Int(textures.pointee.size) >= room {
            (flow.state, flow.state_release) = NodeStateBox.retain(state)
        }
        flow.write(to: textures)
    }

    /// What configure filled in `textures`.
    package init(_ textures: FlowNodeTextures) throws(ModuleError) {
        guard let output = textures.output else { throw ModuleError(.failed, "no output") }
        guard textures.scratch_count <= textures.scratch_capacity else {
            throw ModuleError(.failed, "\(textures.scratch_count) scratch textures, room for \(textures.scratch_capacity)")
        }
        var scratch: [ScratchTexture] = []
        for index in 0..<Int(textures.scratch_count) {
            guard let texture = textures.scratch.flatMap({ $0[index] }) else { throw ModuleError(.failed, "no scratch texture \(index)") }
            try scratch.append(ScratchTexture(FlowScratchTexture(reading: texture)))
        }
        try self.init(output: NodeSpec(FlowNodeSpec(reading: output)), scratch: scratch)
    }
}

extension NodeSpec {
    package init(_ spec: FlowNodeSpec) throws(ModuleError) {
        guard spec.width > 0, spec.height > 0 else { throw ModuleError(.failed, "size \(spec.width) × \(spec.height)") }
        guard let format = TextureFormat(abiCode: spec.pixel_format) else {
            throw ModuleError(.failed, "pixel format \(spec.pixel_format)")
        }
        self.init(
            size: PixelSize(width: Int(spec.width), height: Int(spec.height)),
            pixelFormat: format,
            offset: SIMD2(spec.offset_x, spec.offset_y)
        )
    }

    package var abi: FlowNodeSpec {
        var spec = FlowNodeSpec.empty()
        spec.width = Int32(clamping: size.width)
        spec.height = Int32(clamping: size.height)
        spec.pixel_format = pixelFormat.abiCode
        spec.offset_x = offset.x
        spec.offset_y = offset.y
        return spec
    }
}
