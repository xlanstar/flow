// The nodes of SDK/conformance/SPEC.md for SDKModule.swift.
import FlowModuleSDK
import Foundation
import Metal

/// What probe's `encode` records: fixed slots, as the counters' dictionary allocates in unoptimized builds.
enum Recorded: Int {
    case encode, textures, bindings, bindingOffsetY, bindingMultiplier, inputOffsetX, inputMultiplier, uniforms, headroom, frameInfoLength, frame, scratch

    static let names = [
        "probe_encode", "probe_textures", "probe_bindings", "probe_binding_offset_y", "probe_binding_multiplier", "probe_input_offset_x",
        "probe_input_multiplier", "probe_uniforms", "probe_headroom", "probe_frame_info_length", "probe_frame", "probe_scratch",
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
    let descriptor = NodeDescriptor(id: "\(moduleID).invert", hook: .main, isPointwise: true)
    let host: ModuleHost
    private let kernel = Prepared<(state: any MTLComputePipelineState, table: any MTL4ArgumentTable)>()

    init(host: ModuleHost) {
        self.host = host
    }

    private var library: URL? {
        try? host.resourcesDirectory().appending(path: "Invert.metallib")
    }

    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        guard let library, FileManager.default.fileExists(atPath: library.path(percentEncoded: false)) else {
            throw ModuleError(.failed, "no Invert.metallib")
        }
        return NodeTextures(output: input)
    }

    func prepare(device: any MTLDevice) throws {
        count("invert_prepare")
        try kernel.make(for: device) {
            guard let library, let function = try device.makeLibrary(URL: library).makeFunction(name: "flow_invert") else {
                throw ModuleError(.failed, "no flow_invert")
            }
            let descriptor = MTL4ArgumentTableDescriptor()
            descriptor.maxTextureBindCount = 2
            return try (device.makeComputePipelineState(function: function), device.makeArgumentTable(descriptor: descriptor))
        }
    }

    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) {
        count("invert_encode")
        guard let (state, table) = kernel.value else { return }
        table.setTexture(pass.input.texture.gpuResourceID, index: 0)
        table.setTexture(pass.output.gpuResourceID, index: 1)
        encoder.setComputePipelineState(state)
        encoder.setArgumentTable(table)
        let width = state.threadExecutionWidth
        encoder.dispatchThreads(
            threadsPerGrid: MTLSize(width: pass.output.width, height: pass.output.height, depth: 1),
            threadsPerThreadgroup: MTLSize(width: width, height: max(state.maxTotalThreadsPerThreadgroup / width / 2, 1), depth: 1)
        )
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

/// FLOW_DISPLAY_FORMAT_* of flow_module.h.
private func code(of format: DisplayPixelFormat) -> Int64 {
    switch format {
    case .bgra8Unorm: 0
    case .rgb10a2Unorm: 1
    case .bgr10a2Unorm: 2
    case .rgba16Float: 3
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
            "hook \(context.hook) scaled \(context.scaledSize.width)x\(context.scaledSize.height)",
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
        // Indexed: `last`, generic, allocates in debug builds.
        record(.scratch, Int64(pass.scratch.count) * 1000 + Int64(pass.scratch.isEmpty ? 0 : pass.scratch[pass.scratch.count - 1].width))
        if pass.bindings.count > 1 {
            record(.bindingOffsetY, Int64((pass.bindings[1].offset.y * 1000).rounded()))
            record(.bindingMultiplier, Int64((pass.bindings[1].multiplier * 1000).rounded()))
        }
        record(.inputOffsetX, Int64((pass.input.offset.x * 1000).rounded()))
        record(.inputMultiplier, Int64((pass.input.multiplier * 1000).rounded()))
        record(.uniforms, Int64(pass.uniformLength))
        record(.headroom, Int64((pass.headroom * 1000).rounded()))
        record(.frameInfoLength, Int64(Metal4NodePass.frameInfoLength))
        pass.storeFrameInfo(at: pass.uniforms)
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
