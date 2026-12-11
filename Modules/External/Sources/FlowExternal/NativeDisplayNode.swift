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

    /// Wraps `node` for its runtime; `metal4Refusal` is why `display.node.metal4` cannot be registered, if it cannot;
    /// `usesState`: both sides list `display.node.state`.
    static func make(
        info: ComponentInfo,
        node: ModuleObject<FlowDisplayNode>,
        metal4Refusal: String?,
        usesState: Bool,
        releases: MainThreadRelease
    ) throws(NativeModuleError) -> any RenderNode {
        let vtable = node.vtable
        guard vtable.configure != nil else { throw .missingFunction("FlowDisplayNode.configure") }
        let descriptor = try NodeDescriptor(id: info.id, json: vtable.descriptor.string)
        if descriptor.qualityLevels > 1, vtable.set_quality == nil { throw .missingFunction("FlowDisplayNode.set_quality") }
        let runtime = vtable.runtime.string
        guard runtime == FLOW_RUNTIME_METAL4 else { throw .incompatible("runtime \(runtime) is unknown") }
        if let metal4Refusal { throw .incompatible(metal4Refusal) }
        guard let interface = vtable.runtime_interface else { throw .missingFunction("FlowDisplayNode.runtime_interface") }
        let metal4 = FlowMetal4Node(reading: interface.assumingMemoryBound(to: FlowMetal4Node.self))
        guard metal4.prepare != nil else { throw .missingFunction("FlowMetal4Node.prepare") }
        guard metal4.encode != nil else { throw .missingFunction("FlowMetal4Node.encode") }
        return NativeMetal4ShaderNode(descriptor: descriptor, node: node, metal4: metal4, usesState: usesState, releases: releases)
    }
}

/// The module's FlowDisplayNode for FLOW_RUNTIME_METAL4 as a Metal4ShaderNode.
// @unchecked Sendable: immutable but `failure`, a Mutex; the ABI lets the module's functions run on the threads it names.
final class NativeMetal4ShaderNode: Metal4ShaderNode, @unchecked Sendable {
    let descriptor: NodeDescriptor
    private let vtable: FlowDisplayNode
    /// The module's node, for its functions.
    var ctx: UnsafeMutableRawPointer? { vtable.ctx }
    private let metal4: FlowMetal4Node
    /// Holds the node, whose `destroy` must run on the main thread.
    private let node: MainThreadRelease.Entry
    private let releases: MainThreadRelease
    /// Reads and passes FlowNodeTextures.state: both sides list `display.node.state`.
    private let usesState: Bool
    /// The first `prepare` failure: the node is not called again, so other nodes stay in the plan.
    private let failure = Mutex<String?>(nil)

    init(
        descriptor: NodeDescriptor,
        node: ModuleObject<FlowDisplayNode>,
        metal4: FlowMetal4Node,
        usesState: Bool,
        releases: MainThreadRelease
    ) {
        self.descriptor = descriptor
        vtable = node.vtable
        self.metal4 = metal4
        self.node = MainThreadRelease.Entry(node)
        self.releases = releases
        self.usesState = usesState
    }

    deinit {
        releases.push(node)
    }

    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        if let failure = failure.withLock({ $0 }) { throw NativeModuleError.prepareFailed(failure) }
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

    func prepare(device: any MTLDevice) throws {
        if let failure = failure.withLock({ $0 }) { throw NativeModuleError.prepareFailed(failure) }
        let (code, message) = withModuleError { metal4.prepare?(vtable.ctx, device, $0) ?? FLOW_ERROR_FAILED }
        guard code == FLOW_OK else {
            let reason = NativeModuleError.failed(code: code, message: message).description
            throw NativeModuleError.prepareFailed(failure.withLock { failure in
                let first = failure ?? reason
                failure = first
                return first
            })
        }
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
                            metal4.encode?(vtable.ctx, encoder, &flow)
                        }
                    }
                }
            }
        }
    }

    var residencySet: (any MTLResidencySet)? {
        metal4.residency_set?(vtable.ctx)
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
        node: NativeMetal4ShaderNode,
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
        let node: NativeMetal4ShaderNode

        init(
            release: @escaping @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void,
            state: UnsafeMutableRawPointer,
            node: NativeMetal4ShaderNode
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
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            throw .invalid("descriptor: not a JSON object")
        }
        let fields = DescriptorFields(object)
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
            readsInput: fields.bool("readsInput") ?? true,
            colorSpace: colorSpace,
            qualityLevels: qualityLevels,
            properties: fields.strings("properties") ?? [],
            bindings: (fields.strings("bindings") ?? []).map(DisplayTextureName.init(rawValue:)),
            savedTexture: fields.string("savedTexture").map(DisplayTextureName.init(rawValue:))
        )
    }
}

/// Typed reads of a descriptor's keys: a missing key is `nil`, one of another type an error.
private struct DescriptorFields {
    let object: [String: Any]

    init(_ object: [String: Any]) {
        self.object = object
    }

    func string(_ key: String) throws(NativeModuleError) -> String? {
        try value(key, "a string") { $0 as? String }
    }

    func strings(_ key: String) throws(NativeModuleError) -> [String]? {
        try value(key, "an array of strings") { $0 as? [String] }
    }

    func bool(_ key: String) throws(NativeModuleError) -> Bool? {
        try value(key, "a boolean") { value in
            guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
            return number.boolValue
        }
    }

    func int(_ key: String) throws(NativeModuleError) -> Int? {
        try value(key, "an integer") { value in
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            return Int(exactly: number.doubleValue)
        }
    }

    private func value<Value>(_ key: String, _ type: String, _ cast: (Any) -> Value?) throws(NativeModuleError) -> Value? {
        guard let value = object[key] else { return nil }
        guard let cast = cast(value) else { throw .invalid("descriptor: \(key) is not \(type)") }
        return cast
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
