// The nodes of SDK/conformance/SPEC.md for SDKModule.swift.
import FlowModuleSDK
import Foundation
import Metal

/// What the nodes' `encode` records: fixed slots, as the counters' dictionary allocates in unoptimized builds.
enum Recorded: Int {
    case encode, textures, bindings, bindingOffsetY, bindingMultiplier, inputOffsetX, inputMultiplier, uniforms, headroom, frameInfoLength, frame, scratch
    case invertEncode, samplerEncode, frameBlendWindow, frameBlendPosition, frameBlendIndexStep

    static let names = [
        "probe_encode", "probe_textures", "probe_bindings", "probe_binding_offset_y", "probe_binding_multiplier", "probe_input_offset_x",
        "probe_input_multiplier", "probe_uniforms", "probe_headroom", "probe_frame_info_length", "probe_frame", "probe_scratch", "invert_encode",
        "sampler_encode", "frame_blend_window", "frame_blend_position", "frame_blend_index_step",
    ]
}

/// Zeroed slots, written by the thread that encodes and read by the test after it.
nonisolated(unsafe) let recorded = calloc(Recorded.names.count, MemoryLayout<Int64>.size).unsafelyUnwrapped
    .bindMemory(to: Int64.self, capacity: Recorded.names.count)

private func record(_ slot: Recorded, _ value: Int64) {
    recorded[slot.rawValue] = value
}

/// Counts its release in "node_destroy", and in "node_destroy_off_main" off the main thread.
class CountedNode: @unchecked Sendable {
    // @unchecked Sendable: no state.
    deinit {
        count("node_destroy")
        if pthread_main_np() == 0 { count("node_destroy_off_main") }
    }
}

/// Holds what `prepare` made; read on the Render thread after it, when the lock is free but for a moment.
final class Prepared<Value>: @unchecked Sendable {
    // @unchecked Sendable: the value is guarded by `lock`, and Metal objects may be used on any thread.
    private let lock = NSLock()
    private var stored: (device: UInt64, value: Value)?

    var value: Value? { lock.withLock { stored?.value } }

    /// Keeps the first value `make` returns; refuses another device afterwards.
    func make(for device: any MTLDevice, _ make: () throws -> Value) throws {
        if let made = lock.withLock({ stored?.device }) {
            guard made == device.registryID else { throw ModuleError(.failed, "made for another device") }
            return
        }
        let made = try make()
        lock.withLock { stored = stored ?? (device.registryID, made) }
    }
}

final class SDKInvertNode: CountedNode, Metal4ShaderNode, @unchecked Sendable {
    let descriptor: NodeDescriptor
    let host: ModuleHost
    private let kernel = Metal4ComputeKernel(function: "flow_invert", textures: 2)

    init(host: ModuleHost, id: String = "\(moduleID).invert") {
        descriptor = NodeDescriptor(id: id, hook: .main, isPointwise: true)
        self.host = host
    }

    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        guard let library = try? host.resourcesDirectory().appending(path: "Invert.metallib"),
              FileManager.default.fileExists(atPath: library.path(percentEncoded: false))
        else { throw ModuleError(.failed, "no Invert.metallib") }
        return NodeTextures(output: input)
    }

    func prepare(device: any MTLDevice) throws {
        count("invert_prepare")
        try kernel.prepare(device: device, library: host.makeShaderLibrary(device: device))
    }

    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) {
        record(.invertEncode, recorded[Recorded.invertEncode.rawValue] + 1)
        kernel.dispatch(encoder, size: pass.output) { table in
            table.setTexture(pass.input.texture.gpuResourceID, index: 0)
            table.setTexture(pass.output.gpuResourceID, index: 1)
        }
    }
}

/// Draws as invert in a pass of Flow's, subtracting from the white its `encode` writes.
final class SDKSamplerNode: CountedNode, Metal4SamplerNode, @unchecked Sendable {
    let descriptor = NodeDescriptor(id: "\(moduleID).sampler", hook: .scaled)
    let host: ModuleHost
    private let library = Prepared<any MTLLibrary>()

    init(host: ModuleHost) {
        self.host = host
    }

    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        guard let library = try? host.resourcesDirectory().appending(path: "Invert.metallib"),
              FileManager.default.fileExists(atPath: library.path(percentEncoded: false))
        else { throw ModuleError(.failed, "no Invert.metallib") }
        return NodeTextures(output: input)
    }

    func prepare(device: any MTLDevice) throws -> Metal4SamplerFunction {
        count("sampler_prepare")
        try library.make(for: device) { try host.makeShaderLibrary(device: device) }
        // swiftlint:disable:next force_unwrapping - Made above.
        return Metal4SamplerFunction(library: library.value!, name: "flow_invert_sample")
    }

    func encode(_ pass: Metal4SamplerPass) {
        record(.samplerEncode, recorded[Recorded.samplerEncode.rawValue] + 1)
        pass.storeUniform(SIMD4<Float>(repeating: 1), at: 0)
    }
}

/// Makes `passes` nodes that draw as invert; counts its release in "inversion_destroy".
final class SDKInversionType: NodeType, @unchecked Sendable {
    // @unchecked Sendable: immutable.
    let id = "\(moduleID).inversion"
    let title = "Inversion"
    let parameters = [
        NodeParameter(name: "passes", title: "Passes", kind: .number(1...3, isInteger: true), defaultValue: .int(1)),
        NodeParameter(name: "label", title: "Label", kind: .choice(["a", "b"]), defaultValue: .string("a")),
    ]
    let host: ModuleHost

    init(host: ModuleHost) {
        self.host = host
    }

    deinit {
        count("inversion_destroy")
    }

    func make(_ arguments: [String: PropertyValue]) throws -> [any RenderNode] {
        count("inversion_make")
        let passes = Int(arguments["passes"]?.double ?? 0)
        store("inversion_passes", Int64(passes))
        return (0..<passes).map { _ in SDKInvertNode(host: host, id: id) }
    }

    func update(_ nodes: [any RenderNode], with arguments: [String: PropertyValue]) -> Bool {
        count("inversion_update")
        return nodes.count == Int(arguments["passes"]?.double ?? 0)
    }
}

/// flow_invert on each plane of a frame.
final class SDKFrameInvertNode: CountedNode, Metal4FilterNode, @unchecked Sendable {
    let id = "\(moduleID).frame-invert"
    let pixelFormats: [VideoPixelFormat] = [.nv12, .p010]
    let host: ModuleHost
    private let kernel = Metal4ComputeKernel(function: "flow_invert", textures: 2)

    init(host: ModuleHost) {
        self.host = host
    }

    func prepare(input: StreamSpec, device: any MTLDevice) throws -> StreamSpec {
        count("frame_invert_prepare")
        try kernel.prepare(device: device, library: host.makeShaderLibrary(device: device))
        return input
    }

    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4FramePass) {
        count("frame_invert_encode")
        for plane in 0..<pass.output.count {
            kernel.dispatch(encoder, size: pass.output[plane]) { table in
                table.setTexture(pass.input[plane].gpuResourceID, index: 0)
                table.setTexture(pass.output[plane].gpuResourceID, index: 1)
            }
        }
    }
}

/// Makes one frame-invert; counts its release in "frame_inversion_destroy".
final class SDKFrameInversionType: NodeType, @unchecked Sendable {
    // @unchecked Sendable: immutable.
    let id = "\(moduleID).frame-inversion"
    let title = "Frame Inversion"
    let graph = NodeGraph.frame
    let parameters: [NodeParameter] = []
    let host: ModuleHost

    init(host: ModuleHost) {
        self.host = host
    }

    deinit {
        count("frame_inversion_destroy")
    }

    func make(_ arguments: [String: PropertyValue]) throws -> [any RenderNode] {
        count("frame_inversion_make")
        return [SDKFrameInvertNode(host: host)]
    }
}

/// An interpolator to twice the frame rate: mixes the current frame and the next by `position`.
final class SDKFrameBlendNode: CountedNode, Metal4FilterNode, @unchecked Sendable {
    let id = "\(moduleID).frame-blend"
    let pixelFormats: [VideoPixelFormat] = [.nv12, .p010]
    let window = FrameWindow(after: 1)
    let passesInputFrames = true
    let host: ModuleHost
    private let kernel = Metal4ComputeKernel(function: "flow_blend", textures: 3, buffers: 1)
    private let position = Prepared<BlendPosition>()

    init(host: ModuleHost) {
        self.host = host
    }

    func prepare(input: StreamSpec, device: any MTLDevice) throws -> StreamSpec {
        count("frame_blend_prepare")
        guard let rate = input.frameRate else { throw ModuleError(.failed, "unknown frame rate") }
        try kernel.prepare(device: device, library: host.makeShaderLibrary(device: device))
        try position.make(for: device) { try BlendPosition(device: device) }
        var output = input
        output.frameRate = Rational(rate.numerator * 2, rate.denominator)
        return output
    }

    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4FramePass) {
        guard let position = position.value else { return }
        let (current, next) = (pass.frame(0), pass.frame(1))
        count("frame_blend_encode")
        record(.frameBlendWindow, Int64(window.before + 1 + window.after))
        record(.frameBlendPosition, Int64((pass.position * 1000).rounded()))
        record(.frameBlendIndexStep, Int64(next.index - current.index))
        position.buffer.contents().storeBytes(of: Float(pass.position), as: Float.self)
        for plane in 0..<pass.output.count {
            kernel.dispatch(encoder, size: pass.output[plane]) { table in
                table.setTexture(current.planes[plane].gpuResourceID, index: 0)
                table.setTexture(next.planes[plane].gpuResourceID, index: 1)
                table.setTexture(pass.output[plane].gpuResourceID, index: 2)
                table.setAddress(position.buffer.gpuAddress, index: 0)
            }
        }
    }

    var residencySet: (any MTLResidencySet)? { position.value?.residencySet }
}

/// flow_blend's position, which `encode` writes: the GPU has finished the frame before.
final class BlendPosition {
    let buffer: any MTLBuffer
    let residencySet: any MTLResidencySet

    init(device: any MTLDevice) throws {
        guard let buffer = device.makeBuffer(length: MemoryLayout<Float>.size, options: .storageModeShared) else {
            throw ModuleError(.failed, "cannot make a buffer")
        }
        self.buffer = buffer
        residencySet = try device.makeResidencySet(descriptor: MTLResidencySetDescriptor())
        residencySet.addAllocation(buffer)
        residencySet.commit()
    }
}

/// Makes one frame-blend; counts its release in "frame_blend_destroy".
final class SDKFrameBlendType: NodeType, @unchecked Sendable {
    // @unchecked Sendable: immutable.
    let id = "\(moduleID).frame-blend"
    let title = "Frame Blend"
    let graph = NodeGraph.frame
    let parameters: [NodeParameter] = []
    let host: ModuleHost

    init(host: ModuleHost) {
        self.host = host
    }

    deinit {
        count("frame_blend_destroy")
    }

    func make(_ arguments: [String: PropertyValue]) throws -> [any RenderNode] {
        count("frame_blend_make")
        return [SDKFrameBlendNode(host: host)]
    }
}

/// `value` as text, keys sorted.
private func describe(_ value: PropertyValue) -> String {
    switch value {
    case .array(let values): "[\(values.map(describe).joined(separator: ","))]"
    case .object(let values): "{\(values.sorted { $0.key < $1.key }.map { "\($0.key):\(describe($0.value))" }.joined(separator: ","))}"
    default: "\(value)"
    }
}

/// FLOW_TEXTURE_FORMAT_* of flow_module.h.
private func code(of format: TextureFormat) -> Int64 {
    switch format {
    case .r16Float: 0
    case .rg16Float: 1
    case .rgba16Float: 2
    case .r32Float: 3
    case .rg32Float: 4
    case .rgba32Float: 5
    }
}

/// Records what Flow passes; `encode` must not allocate, as on the Render thread. Fractions are stored × 1000.
final class SDKProbeNode: CountedNode, Metal4ShaderNode, @unchecked Sendable {
    let descriptor: NodeDescriptor
    private let residency = Prepared<any MTLResidencySet>()

    init(id: String) {
        descriptor = NodeDescriptor(
            id: id, hook: .scaled, readsInput: false, colorSpace: .linearRGB, qualityLevels: 2,
            properties: ["com.example.strength"], bindings: ["MAIN", "NATIVE"], savedTexture: "PROBE"
        )
    }

    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        count("probe_configure")
        store("probe_spec_width", Int64(input.size.width))
        store("probe_spec_height", Int64(input.size.height))
        store("probe_spec_format", code(of: input.pixelFormat))
        store("probe_spec_offset_y", Int64((input.offset.y * 1000).rounded()))
        let main = context.bindings["MAIN"]
        store("probe_context", text: [
            "input \(input.size.width)x\(input.size.height) \(input.pixelFormat) \(input.offset.x),\(input.offset.y)",
            "hook \(context.hook) source \(context.nativeSize.width)x\(context.nativeSize.height) scaled \(context.scaledSize.width)x\(context.scaledSize.height)",
            "properties \(context.properties.sorted { $0.key < $1.key }.map { "\($0.key)=\(describe($0.value))" }.joined(separator: " "))",
            "peaks \(context.sourcePeak.map { "\($0)" } ?? "none") \(context.targetPeak.map { "\($0)" } ?? "none")",
            "MAIN \(main.map { "\($0.size.width)x\($0.size.height) \($0.pixelFormat) \($0.offset.x),\($0.offset.y)" } ?? "none")",
        ].joined(separator: "; "))
        let output = NodeSpec(size: PixelSize(width: input.size.width * 2, height: input.size.height), pixelFormat: .rgba16Float, offset: SIMD2(0.25, -0.5))
        let quarter = PixelSize(width: input.size.width / 4, height: input.size.height / 4)
        return NodeTextures(output: output, scratch: [ScratchTexture(size: quarter, format: .r16Float), ScratchTexture(size: input.size, format: .rgba32Float)])
    }

    func setQuality(_ level: Int) {
        store("probe_quality", Int64(level))
    }

    func prepare(device: any MTLDevice) throws {
        count("probe_prepare")
        try residency.make(for: device) { try device.makeResidencySet(descriptor: MTLResidencySetDescriptor()) }
    }

    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) {
        record(.encode, recorded[Recorded.encode.rawValue] + 1)
        // Swift's textures are never nil: the SDK read them all.
        record(.textures, 1)
        record(.bindings, Int64(pass.bindings.count))
        let last = pass.scratch.count - 1
        record(.scratch, Int64(pass.scratch.count) * 1000 + Int64(last < 0 ? 0 : pass.scratch[last].width))
        if pass.bindings.count > 1 {
            record(.bindingOffsetY, Int64((pass.bindings[1].offset.y * 1000).rounded()))
            record(.bindingMultiplier, Int64((pass.bindings[1].multiplier * 1000).rounded()))
        }
        record(.inputOffsetX, Int64((pass.input.offset.x * 1000).rounded()))
        record(.inputMultiplier, Int64((pass.input.multiplier * 1000).rounded()))
        record(.uniforms, Int64(pass.uniformLength))
        record(.headroom, Int64((pass.headroom * 1000).rounded()))
        record(.frameInfoLength, Int64(Metal4NodePass.frameInfoLength))
        pass.storeFrameInfo()
        // Unread: puts `storeUniform` under DataPlaneAllocationTests.
        pass.storeUniform(UInt32(1), at: Metal4NodePass.frameInfoLength)
        // FlowFrameInfo.frame, after the float4 size and float2 textureOffset.
        record(.frame, Int64(pass.uniforms.load(fromByteOffset: 24, as: UInt32.self)))
    }

    var residencySet: (any MTLResidencySet)? { residency.value }
}

final class SDKBrokenNode: CountedNode, Metal4ShaderNode, @unchecked Sendable {
    let descriptor = NodeDescriptor(id: "\(moduleID).broken", hook: .main)

    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        NodeTextures(output: input)
    }

    func prepare(device: any MTLDevice) throws {
        count("broken_prepare")
        throw ModuleError(.failed, "broken on purpose")
    }

    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) {}
}
