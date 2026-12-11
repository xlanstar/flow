import FlowMedia
import FlowMetal
import FlowModuleABI
import FlowModuleAPI
import FlowPlayerAPI
import Foundation
import Metal
import Synchronization

/// A FlowDisplayNode as the node protocol of its runtime.
enum NativeDisplayNode {
    /// Hooks by their names in flow_module.h, which keep `Hook.description`'s.
    static let hooks: [(name: String, hook: Hook)] = [
        ("plane(luma)", .plane(.luma)), ("plane(chroma)", .plane(.chroma)), ("plane(alpha)", .plane(.alpha)),
        ("plane(rgb)", .plane(.rgb)), ("plane(xyz)", .plane(.xyz)), ("plane-scaled(chroma)", .planeScaled(.chroma)),
        ("plane-scaled(alpha)", .planeScaled(.alpha)), ("native", .native), ("main", .main), ("linear", .linear),
        ("sigmoid", .sigmoid), ("pre-kernel", .preKernel), ("scale", .scale), ("post-kernel", .postKernel),
        ("scaled", .scaled), ("tonemap", .tonemap), ("output", .output), ("overlay", .overlay), ("dither", .dither),
    ]

    static let colorSpaces: [(name: String, colorSpace: NodeColorSpace)] = [
        ("yCbCr", .yCbCr), ("nonlinearRGB", .nonlinearRGB), ("linearRGB", .linearRGB),
    ]

    /// Scratch textures configure has room for.
    static let scratchCapacity = 32

    /// Wraps `node` for its runtime with what both sides use; `arguments`, the JSON of the entry that made the node (empty
    /// for a registered one), key a sampler's function.
    static func make(
        id: String,
        node: ModuleObject<FlowDisplayNode>,
        capabilities: DisplayNodeCapabilities,
        arguments: String = "",
        releases: MainThreadRelease
    ) throws(NativeModuleError) -> any RenderNode {
        let usesState = capabilities.usesState
        let vtable = node.vtable
        guard vtable.configure != nil else { throw .missingFunction("FlowDisplayNode.configure") }
        let descriptor = try NodeDescriptor(id: id, json: vtable.descriptor.string)
        if descriptor.qualityLevels > 1, vtable.set_quality == nil { throw .missingFunction("FlowDisplayNode.set_quality") }
        let runtime = vtable.runtime.string
        guard runtime == FLOW_RUNTIME_METAL4 else { throw .incompatible("runtime \(runtime) is unknown") }
        if let refusal = descriptor.isSampler ? capabilities.samplerRefusal : capabilities.metal4Refusal {
            throw .incompatible(refusal)
        }
        guard let interface = vtable.runtime_interface else { throw .missingFunction("FlowDisplayNode.runtime_interface") }
        if descriptor.isSampler {
            let sampler = FlowMetal4Sampler(reading: interface.assumingMemoryBound(to: FlowMetal4Sampler.self))
            guard sampler.prepare != nil else { throw .missingFunction("FlowMetal4Sampler.prepare") }
            return NativeMetal4SamplerNode(
                descriptor: descriptor, node: node, sampler: sampler, functionKey: "external/\(id)/\(arguments)", usesState: usesState,
                releases: releases
            )
        }
        let metal4 = FlowMetal4Node(reading: interface.assumingMemoryBound(to: FlowMetal4Node.self))
        guard metal4.prepare != nil else { throw .missingFunction("FlowMetal4Node.prepare") }
        guard metal4.encode != nil else { throw .missingFunction("FlowMetal4Node.encode") }
        return NativeMetal4ShaderNode(descriptor: descriptor, node: node, metal4: metal4, usesState: usesState, releases: releases)
    }
}

/// Why `display.node.metal4` and `display.sampler.metal4` cannot be used, if they cannot, and whether both sides list
/// `display.node.state`.
struct DisplayNodeCapabilities {
    let metal4Refusal: String?
    let samplerRefusal: String?
    let usesState: Bool
}

@MainActor
extension DisplayNodeCapabilities {
    init(_ registry: NativeRegistry) {
        metal4Refusal = registry.refusal(of: FLOW_CAP_DISPLAY_NODE_METAL4)
        samplerRefusal = registry.refusal(of: FLOW_CAP_DISPLAY_SAMPLER_METAL4)
        usesState = registry.refusal(of: FLOW_CAP_DISPLAY_NODE_STATE) == nil
    }
}

/// What the module's FlowDisplayNode does whatever its runtime interface: configure, quality, and the first `prepare`
/// failure.
// @unchecked Sendable: immutable but `failure`, a Mutex; the ABI lets the module's functions run on the threads it names.
class NativeShaderNode: @unchecked Sendable {
    let descriptor: NodeDescriptor
    private let vtable: FlowDisplayNode
    /// The module's node, for its functions.
    var ctx: UnsafeMutableRawPointer? { vtable.ctx }
    /// Holds the node, whose `destroy` must run on the main thread.
    private let node: MainThreadRelease.Entry
    private let releases: MainThreadRelease
    /// Reads and passes FlowNodeTextures.state: both sides list `display.node.state`.
    let usesState: Bool
    /// The first `prepare` failure: the node is not called again, so other nodes stay in the plan.
    private let failure = Mutex<String?>(nil)

    init(descriptor: NodeDescriptor, node: ModuleObject<FlowDisplayNode>, usesState: Bool, releases: MainThreadRelease) {
        self.descriptor = descriptor
        vtable = node.vtable
        self.node = MainThreadRelease.Entry(node)
        self.releases = releases
        self.usesState = usesState
    }

    deinit {
        releases.push(node)
    }

    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        try checkPrepared()
        let json = try context.abiJSON()
        var spec = FlowNodeSpec(input)
        var output = FlowNodeSpec.empty()
        var scratch = [FlowScratchTexture](repeating: .empty(), count: NativeDisplayNode.scratchCapacity)
        var textures = FlowNodeTextures.empty()
        let (code, message) = withUnsafeMutablePointer(to: &output) { output in
            scratch.withUnsafeMutableBufferPointer { scratch in
                let base = scratch.baseAddress.unsafelyUnwrapped
                let pointers: [UnsafeMutablePointer<FlowScratchTexture>?] = scratch.indices.map { base + $0 }
                return pointers.withUnsafeBufferPointer { pointers in
                    textures.output = output
                    textures.scratch = pointers.baseAddress
                    textures.scratch_capacity = UInt32(pointers.count)
                    return withFlowStr(json) { json in
                        withModuleError { vtable.configure?(vtable.ctx, &spec, json, &textures, $0) ?? FLOW_ERROR_FAILED }
                    }
                }
            }
        }
        guard code == FLOW_OK else { throw NativeModuleError.failed(code: code, message: message) }
        // Taken before anything else can fail, so the module's state is released whatever follows.
        let state = usesState ? textures.state.map { state in
            NativeNodeState(state, release: textures.state_release, node: self, releases: releases)
        } : nil
        let count = Int(textures.scratch_count)
        guard count <= scratch.count else { throw NativeModuleError.invalid("\(count) scratch textures, room for \(scratch.count)") }
        return try NodeTextures(output: NodeSpec(output), scratch: scratch.prefix(count).map(ScratchTexture.init), state: state)
    }

    func setQuality(_ level: Int) {
        vtable.set_quality?(vtable.ctx, Int32(clamping: level))
    }

    /// Throws the first `prepare` failure, if any.
    func checkPrepared() throws(NativeModuleError) {
        if let failure = failure.withLock({ $0 }) { throw .prepareFailed(failure) }
    }

    /// `prepare`'s failure, kept unless an earlier one was.
    func prepareFailed(code: Int32, message: String) -> NativeModuleError {
        let reason = NativeModuleError.failed(code: code, message: message).description
        let first = failure.withLock { failure in
            let first = failure ?? reason
            failure = first
            return first
        }
        return .prepareFailed(first)
    }
}

/// The module's FlowDisplayNode for FLOW_RUNTIME_METAL4 as a Metal4ShaderNode.
// @unchecked Sendable: as NativeShaderNode.
final class NativeMetal4ShaderNode: NativeShaderNode, Metal4ShaderNode, @unchecked Sendable {
    private let metal4: FlowMetal4Node

    init(
        descriptor: NodeDescriptor,
        node: ModuleObject<FlowDisplayNode>,
        metal4: FlowMetal4Node,
        usesState: Bool,
        releases: MainThreadRelease
    ) {
        self.metal4 = metal4
        super.init(descriptor: descriptor, node: node, usesState: usesState, releases: releases)
    }

    func prepare(device: any MTLDevice) throws {
        try checkPrepared()
        let (code, message) = withModuleError { metal4.prepare?(ctx, device, $0) ?? FLOW_ERROR_FAILED }
        guard code == FLOW_OK else { throw prepareFailed(code: code, message: message) }
    }

    // Render thread: the pass and its bindings on the stack, and a `while` loop, whose iterator unoptimized builds would
    // allocate.
    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) {
        let count = pass.bindings.count
        withUnsafeTemporaryAllocation(of: FlowMetal4NodeTexture.self, capacity: count) { textures in
            withUnsafeTemporaryAllocation(of: UnsafePointer<FlowMetal4NodeTexture>?.self, capacity: count) { pointers in
                var index = 0
                while index < count {
                    let binding = pass.bindings[index]
                    var texture = FlowMetal4NodeTexture.empty()
                    texture.texture = .passUnretained(binding.texture)
                    texture.offset_x = binding.transform.offset.x
                    texture.offset_y = binding.transform.offset.y
                    texture.multiplier = binding.multiplier
                    textures.initializeElement(at: index, to: texture)
                    pointers.initializeElement(at: index, to: UnsafePointer(textures.baseAddress.unsafelyUnwrapped + index))
                    index += 1
                }
                withUnsafeTemporaryAllocation(byteCount: Metal4NodePass.frameInfoLength, alignment: 16) { frameInfo in
                    let frameInfo = frameInfo.baseAddress.unsafelyUnwrapped
                    pass.storeFrameInfo(at: frameInfo)
                    var flow = FlowMetal4NodePass.empty()
                    flow.input = .passUnretained(pass.input)
                    flow.input_offset_x = pass.inputTransform.offset.x
                    flow.input_offset_y = pass.inputTransform.offset.y
                    flow.input_multiplier = pass.inputMultiplier
                    flow.bindings = UnsafePointer(pointers.baseAddress)
                    flow.binding_count = UInt32(count)
                    flow.output = .passUnretained(pass.output)
                    flow.uniforms = pass.uniforms
                    flow.uniform_address = pass.uniformAddress
                    flow.uniform_length = UInt32(Metal4NodePass.uniformLength)
                    flow.headroom = pass.headroom
                    flow.frame_info = UnsafeRawPointer(frameInfo)
                    flow.frame_info_length = UInt32(Metal4NodePass.frameInfoLength)
                    flow.state = (pass.state as? NativeNodeState)?.pointer
                    // An array of Objective-C protocol existentials is an array of object pointers, as C's.
                    pass.scratch.withUnsafeBufferPointer { scratch in
                        scratch.withMemoryRebound(to: (any MTLTexture)?.self) { scratch in
                            flow.scratch = scratch.baseAddress
                            flow.scratch_count = UInt32(scratch.count)
                            metal4.encode?(ctx, encoder, &flow)
                        }
                    }
                }
            }
        }
    }

    var residencySet: (any MTLResidencySet)? {
        metal4.residency_set?(ctx)
    }
}

/// The module's FlowDisplayNode for FLOW_RUNTIME_METAL4 with "isSampler" as a Metal4SamplerNode.
// @unchecked Sendable: as NativeShaderNode.
final class NativeMetal4SamplerNode: NativeShaderNode, Metal4SamplerNode, @unchecked Sendable {
    private let sampler: FlowMetal4Sampler
    /// `external/<node id>/<entry's arguments>`: the node's id starts with the module's, which gives the same function for
    /// the same id and arguments.
    let functionKey: String

    init(
        descriptor: NodeDescriptor,
        node: ModuleObject<FlowDisplayNode>,
        sampler: FlowMetal4Sampler,
        functionKey: String,
        usesState: Bool,
        releases: MainThreadRelease
    ) {
        self.sampler = sampler
        self.functionKey = functionKey
        super.init(descriptor: descriptor, node: node, usesState: usesState, releases: releases)
    }

    func prepare(device: any MTLDevice) throws -> MTL4FunctionDescriptor {
        try checkPrepared()
        var function = FlowMetal4SamplerFunction.empty()
        let (code, message) = withModuleError { sampler.prepare?(ctx, device, &function, $0) ?? FLOW_ERROR_FAILED }
        guard code == FLOW_OK else { throw prepareFailed(code: code, message: message) }
        // +0, which the descriptors retain: the module keeps them only until `destroy`.
        let name = function.name.string
        guard let library = function.library?.takeUnretainedValue(), !name.isEmpty else {
            throw prepareFailed(code: FLOW_ERROR_FAILED, message: "FlowMetal4SamplerFunction has no library or name")
        }
        guard library.device.registryID == device.registryID else {
            throw prepareFailed(code: FLOW_ERROR_FAILED, message: "the library is of another device")
        }
        // `functionNames` lists no function without `[[visible]]`. Failing here leaves only this node out; a failed
        // pipeline would take every node out of the plan and be compiled again at each change.
        guard library.functionNames.contains(name) else {
            throw prepareFailed(code: FLOW_ERROR_FAILED, message: "the library has no function \(name)")
        }
        let base = MTL4LibraryFunctionDescriptor()
        base.name = name
        base.library = library
        guard let constants = function.constants?.takeUnretainedValue() else { return base }
        let specialized = MTL4SpecializedFunctionDescriptor()
        specialized.functionDescriptor = base
        specialized.constantValues = constants
        return specialized
    }

    // Render thread: the module's state is the pointer its own `configure` gave.
    func encode(uniforms: UnsafeMutableRawPointer, headroom: Double, state: (any NodeState)?) {
        sampler.encode?(ctx, uniforms, UInt32(Metal4NodePass.uniformLength), headroom, (state as? NativeNodeState)?.pointer)
    }

    var residencySet: (any MTLResidencySet)? {
        sampler.residency_set?(ctx)
    }
}

/// A FlowNodeTextures.state as `NodeTextures.state`: once the pipelines that hold it and their frames let go of it,
/// `state_release` runs on the main thread, before the node's `destroy`.
// @unchecked Sendable: immutable; the module's state is passed only to its node's functions.
final class NativeNodeState: @unchecked Sendable {
    /// For FlowMetal4NodePass.state.
    let pointer: UnsafeMutableRawPointer
    /// Made at `configure`, on the main thread, so a release on the Render thread or a GPU completion thread allocates
    /// nothing; `nil` without `state_release`.
    private let release: MainThreadRelease.Entry?
    private let releases: MainThreadRelease

    init(
        _ pointer: UnsafeMutableRawPointer,
        release: (@convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void)?,
        node: NativeShaderNode,
        releases: MainThreadRelease
    ) {
        self.pointer = pointer
        self.release = release.map { MainThreadRelease.Entry(Release(release: $0, state: pointer, node: node)) }
        self.releases = releases
    }

    deinit {
        if let release { releases.push(release) }
    }

    /// Calls `state_release` as the main thread releases it; holds the node until then, so its `destroy` comes after.
    // @unchecked Sendable: created and released on the main thread; only the release stack moves it in between.
    private final class Release: @unchecked Sendable {
        let release: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void
        let state: UnsafeMutableRawPointer
        let node: NativeShaderNode

        init(
            release: @escaping @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void,
            state: UnsafeMutableRawPointer,
            node: NativeShaderNode
        ) {
            self.release = release
            self.state = state
            self.node = node
        }

        deinit {
            release(node.ctx, state)
        }
    }
}

extension NodeDescriptor {
    /// From a FlowDisplayNode's descriptor JSON.
    init(id: String, json: String) throws(NativeModuleError) {
        let fields = try JSONFields(json, "descriptor")
        guard let hookName = try fields.string("hook") else { throw .invalid("descriptor: no hook") }
        guard let hook = NativeDisplayNode.hooks.first(where: { $0.name == hookName })?.hook else {
            throw .invalid("descriptor: unknown hook \(hookName)")
        }
        var colorSpace: NodeColorSpace?
        if let name = try fields.string("colorSpace") {
            guard let space = NativeDisplayNode.colorSpaces.first(where: { $0.name == name })?.colorSpace else {
                throw .invalid("descriptor: unknown colorSpace \(name)")
            }
            colorSpace = space
        }
        let qualityLevels = try fields.int("qualityLevels") ?? 1
        guard qualityLevels >= 1 else { throw .invalid("descriptor: qualityLevels below 1") }
        try self.init(
            id: id,
            placement: .display(hook),
            isPointwise: fields.bool("isPointwise") ?? false,
            isSampler: fields.bool("isSampler") ?? false,
            readsInput: fields.bool("readsInput") ?? true,
            colorSpace: colorSpace,
            qualityLevels: qualityLevels,
            properties: fields.strings("properties") ?? [],
            bindings: (fields.strings("bindings") ?? []).map(DisplayTextureName.init(rawValue:)),
            savedTexture: fields.string("savedTexture").map(DisplayTextureName.init(rawValue:))
        )
    }
}

extension NodeContext {
    /// As JSON for FlowDisplayNode.configure.
    func abiJSON() throws(NativeModuleError) -> String {
        let object: [String: Any] = [
            "hook": NativeDisplayNode.hooks.first { $0.hook == hook }?.name ?? hook.description,
            "scaledSize": ["width": scaledSize.width, "height": scaledSize.height],
            "properties": properties.mapValues(\.jsonObject),
            "sourcePeak": sourcePeak ?? NSNull(),
            "targetPeak": targetPeak ?? NSNull(),
            "arguments": arguments.mapValues(\.jsonObject),
            "bindings": Dictionary(uniqueKeysWithValues: bindings.map { ($0.key.rawValue, $0.value.jsonObject) }),
        ]
        // JSONSerialization raises on a value JSON cannot hold, such as NaN.
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        else { throw .invalid("the node context is not valid JSON") }
        return String(decoding: data, as: UTF8.self)
    }
}

extension NodeSpec {
    var jsonObject: [String: Any] {
        [
            "width": texture.size.width,
            "height": texture.size.height,
            "pixelFormat": Int(FlowNodeSpec.code(of: texture.pixelFormat)),
            "offset": ["x": transform.offset.x, "y": transform.offset.y],
        ]
    }

    /// The node's output: a positive size and a FLOW_DISPLAY_FORMAT_*.
    init(_ spec: FlowNodeSpec) throws(NativeModuleError) {
        guard spec.width > 0, spec.height > 0 else { throw .invalid("output size \(spec.width) × \(spec.height)") }
        guard let format = DisplayPixelFormat.allCases.first(where: { FlowNodeSpec.code(of: $0) == spec.pixel_format }) else {
            throw .invalid("output pixel format \(spec.pixel_format)")
        }
        self.init(
            texture: TextureSpec(size: PixelSize(width: Int(spec.width), height: Int(spec.height)), pixelFormat: format),
            transform: TextureTransform(offset: SIMD2(spec.offset_x, spec.offset_y))
        )
    }
}

extension ScratchTexture {
    /// What configure wrote: a positive size and a FLOW_SCRATCH_FORMAT_*.
    init(_ texture: FlowScratchTexture) throws(NativeModuleError) {
        guard texture.width > 0, texture.height > 0 else { throw .invalid("scratch size \(texture.width) × \(texture.height)") }
        guard let format = Format.allCases.first(where: { FlowScratchTexture.code(of: $0) == texture.format }) else {
            throw .invalid("scratch format \(texture.format)")
        }
        self.init(size: PixelSize(width: Int(texture.width), height: Int(texture.height)), format: format)
    }
}

extension FlowScratchTexture {
    /// FLOW_SCRATCH_FORMAT_*.
    static func code(of format: ScratchTexture.Format) -> Int32 {
        switch format {
        case .r16Float: FLOW_SCRATCH_FORMAT_R16F
        case .rg16Float: FLOW_SCRATCH_FORMAT_RG16F
        case .rgba16Float: FLOW_SCRATCH_FORMAT_RGBA16F
        case .r32Float: FLOW_SCRATCH_FORMAT_R32F
        case .rg32Float: FLOW_SCRATCH_FORMAT_RG32F
        case .rgba32Float: FLOW_SCRATCH_FORMAT_RGBA32F
        }
    }
}

extension FlowNodeSpec {
    /// FLOW_DISPLAY_FORMAT_*.
    static func code(of format: DisplayPixelFormat) -> Int32 {
        switch format {
        case .bgra8Unorm: FLOW_DISPLAY_FORMAT_BGRA8
        case .rgb10a2Unorm: FLOW_DISPLAY_FORMAT_RGB10A2
        case .bgr10a2Unorm: FLOW_DISPLAY_FORMAT_BGR10A2
        case .rgba16Float: FLOW_DISPLAY_FORMAT_RGBA16F
        }
    }

    init(_ spec: NodeSpec) {
        self = .empty()
        width = Int32(clamping: spec.texture.size.width)
        height = Int32(clamping: spec.texture.size.height)
        pixel_format = Self.code(of: spec.texture.pixelFormat)
        offset_x = spec.transform.offset.x
        offset_y = spec.transform.offset.y
    }
}
