// The nodes of SDK/conformance/SPEC.md for SampleModule.swift.
import Darwin
import FlowModuleSDK
import FlowModuleSDKTesting
import Foundation
import Metal
import Synchronization

/// Logs its release as "node_destroy", and "node_destroy_off_main" off the main thread.
class SampleNode: @unchecked Sendable {
    // @unchecked Sendable: immutable.
    let host: ModuleHost

    init(host: ModuleHost) {
        self.host = host
    }

    deinit {
        host.count("node_destroy")
        if pthread_main_np() == 0 { host.count("node_destroy_off_main") }
    }
}

/// Makes a value on the first `prepare`, thread-safely, and refuses other devices.
final class Prepared<Value: Sendable>: Sendable {
    private let stored = Mutex<(device: UInt64, value: Value)?>(nil)

    /// Render thread: after `prepare`, so the lock is free but for a moment.
    var value: Value? { stored.withLock { $0?.value } }

    func make(for device: any MTLDevice, _ make: () throws -> Value) throws {
        if let made = stored.withLock({ $0?.device }) {
            guard made == device.registryID else { throw ModuleError(.failed, "made for another device") }
            return
        }
        let made = try make()
        stored.withLock { $0 = $0 ?? (device.registryID, made) }
    }
}

final class SampleInvertNode: SampleNode, Metal4ShaderNode, @unchecked Sendable {
    let descriptor: NodeDescriptor
    private let kernel = Metal4ComputeKernel(function: "flow_invert", textures: 2)

    init(host: ModuleHost, id: String = "\(sampleModuleID).invert") {
        descriptor = NodeDescriptor(id: id, hook: .main, isPointwise: true)
        super.init(host: host)
    }

    /// Invert.metallib in the bundle's resources; `nil` without them.
    static func library(_ host: ModuleHost) -> URL? {
        try? host.resourcesDirectory().appending(path: "Invert.metallib")
    }

    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        guard let library = Self.library(host), FileManager.default.fileExists(atPath: library.path(percentEncoded: false)) else {
            throw ModuleError(.failed, "no Invert.metallib")
        }
        return NodeTextures(output: input)
    }

    func prepare(device: any MTLDevice) throws {
        host.count("invert_prepare")
        try kernel.prepare(device: device, library: host.makeShaderLibrary(device: device))
    }

    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) {
        kernel.dispatch(encoder, size: pass.output) { table in
            table.setTexture(pass.input.texture.gpuResourceID, index: 0)
            table.setTexture(pass.output.gpuResourceID, index: 1)
        }
    }
}

/// Draws as invert in a pass of Flow's, subtracting from the white its `encode` writes; its `encode` logs, as probe's.
final class SampleSamplerNode: SampleNode, Metal4SamplerNode, @unchecked Sendable {
    let descriptor = NodeDescriptor(id: "\(sampleModuleID).sampler", hook: .scaled)
    private let library = Prepared<SampleLibrary>()

    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        guard let library = SampleInvertNode.library(host), FileManager.default.fileExists(atPath: library.path(percentEncoded: false)) else {
            throw ModuleError(.failed, "no Invert.metallib")
        }
        return NodeTextures(output: input)
    }

    func prepare(device: any MTLDevice) throws -> Metal4SamplerFunction {
        host.count("sampler_prepare")
        try library.make(for: device) { try SampleLibrary(library: host.makeShaderLibrary(device: device)) }
        // swiftlint:disable:next force_unwrapping - Made above.
        return Metal4SamplerFunction(library: library.value!.library, name: "flow_invert_sample")
    }

    func encode(_ pass: Metal4SamplerPass) {
        host.count("sampler_encode")
        pass.storeUniform(SIMD4<Float>(repeating: 1), at: 0)
    }
}

/// A shader library, which Metal lets any thread use.
struct SampleLibrary: @unchecked Sendable {
    let library: any MTLLibrary
}

/// Makes `passes` nodes that draw as invert; logs its release as "inversion_destroy".
final class SampleInversionType: NodeType, @unchecked Sendable {
    // @unchecked Sendable: immutable.
    let id = "\(sampleModuleID).inversion"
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
        host.count("inversion_destroy")
    }

    func make(_ arguments: [String: PropertyValue]) throws -> [any RenderNode] {
        host.count("inversion_make")
        let passes = Int(arguments["passes"]?.double ?? 0)
        host.record("inversion_passes", passes)
        return (0..<passes).map { _ in SampleInvertNode(host: host, id: id) }
    }

    func update(_ nodes: [any RenderNode], with arguments: [String: PropertyValue]) -> Bool {
        host.count("inversion_update")
        return nodes.count == Int(arguments["passes"]?.double ?? 0)
    }
}

/// flow_invert on each plane of a frame.
final class SampleFrameInvertNode: SampleNode, Metal4FilterNode, @unchecked Sendable {
    let id = "\(sampleModuleID).frame-invert"
    let pixelFormats: [VideoPixelFormat] = [.nv12, .p010]
    private let kernel = Metal4ComputeKernel(function: "flow_invert", textures: 2)

    func prepare(input: StreamSpec, device: any MTLDevice) throws -> StreamSpec {
        host.count("frame_invert_prepare")
        try kernel.prepare(device: device, library: host.makeShaderLibrary(device: device))
        return input
    }

    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4FramePass) {
        host.count("frame_invert_encode")
        for plane in 0..<pass.output.count {
            kernel.dispatch(encoder, size: pass.output[plane]) { table in
                table.setTexture(pass.input[plane].gpuResourceID, index: 0)
                table.setTexture(pass.output[plane].gpuResourceID, index: 1)
            }
        }
    }
}

/// Makes one frame-invert; logs its release as "frame_inversion_destroy".
final class SampleFrameInversionType: NodeType, @unchecked Sendable {
    // @unchecked Sendable: immutable.
    let id = "\(sampleModuleID).frame-inversion"
    let title = "Frame Inversion"
    let graph = NodeGraph.frame
    let parameters: [NodeParameter] = []
    let host: ModuleHost

    init(host: ModuleHost) {
        self.host = host
    }

    deinit {
        host.count("frame_inversion_destroy")
    }

    func make(_ arguments: [String: PropertyValue]) throws -> [any RenderNode] {
        host.count("frame_inversion_make")
        return [SampleFrameInvertNode(host: host)]
    }
}

/// An interpolator to twice the frame rate: mixes the current frame and the next by `position`.
final class SampleFrameBlendNode: SampleNode, Metal4FilterNode, @unchecked Sendable {
    let id = "\(sampleModuleID).frame-blend"
    let pixelFormats: [VideoPixelFormat] = [.nv12, .p010]
    let window = FrameWindow(after: 1)
    let passesInputFrames = true
    private let kernel = Metal4ComputeKernel(function: "flow_blend", textures: 3, buffers: 1)
    private let prepared = Prepared<SamplePosition>()

    func prepare(input: StreamSpec, device: any MTLDevice) throws -> StreamSpec {
        host.count("frame_blend_prepare")
        guard let rate = input.frameRate else { throw ModuleError(.failed, "unknown frame rate") }
        try kernel.prepare(device: device, library: host.makeShaderLibrary(device: device))
        try prepared.make(for: device) { try SamplePosition(device: device) }
        var output = input
        output.frameRate = Rational(rate.numerator * 2, rate.denominator)
        return output
    }

    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4FramePass) {
        guard let position = prepared.value else { return }
        let (current, next) = (pass.frame(0), pass.frame(1))
        host.count("frame_blend_encode")
        host.record("frame_blend_window", window.before + 1 + window.after)
        host.record("frame_blend_position", Int((pass.position * 1000).rounded()))
        host.record("frame_blend_index_step", next.index - current.index)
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

    var residencySet: (any MTLResidencySet)? { prepared.value?.residencySet }
}

/// flow_blend's position, which `encode` writes: the GPU has finished the frame before.
// @unchecked Sendable: only `encode` uses the buffer's contents.
final class SamplePosition: @unchecked Sendable {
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

/// Makes one frame-blend; logs its release as "frame_blend_destroy".
final class SampleFrameBlendType: NodeType, @unchecked Sendable {
    // @unchecked Sendable: immutable.
    let id = "\(sampleModuleID).frame-blend"
    let title = "Frame Blend"
    let graph = NodeGraph.frame
    let parameters: [NodeParameter] = []
    let host: ModuleHost

    init(host: ModuleHost) {
        self.host = host
    }

    deinit {
        host.count("frame_blend_destroy")
    }

    func make(_ arguments: [String: PropertyValue]) throws -> [any RenderNode] {
        host.count("frame_blend_make")
        return [SampleFrameBlendNode(host: host)]
    }
}

/// Logs what Flow passes; fractions × 1000. Its `encode` logs, which allocates: only TestHost runs it.
final class SampleProbeNode: SampleNode, Metal4ShaderNode, @unchecked Sendable {
    let descriptor = NodeDescriptor(
        id: "\(sampleModuleID).probe", hook: .scaled, readsInput: false, colorSpace: .linearRGB, qualityLevels: 2,
        properties: ["com.example.strength"], bindings: ["MAIN", "NATIVE"], savedTexture: "PROBE"
    )
    private let residency = Prepared<SampleResidency>()

    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        host.count("probe_configure")
        host.record("probe_spec_width", input.size.width)
        host.record("probe_spec_height", input.size.height)
        host.record("probe_spec_offset_y", Int((input.offset.y * 1000).rounded()))
        let output = NodeSpec(size: PixelSize(width: input.size.width * 2, height: input.size.height), pixelFormat: .rgba16Float, offset: SIMD2(0.25, -0.5))
        let quarter = PixelSize(width: input.size.width / 4, height: input.size.height / 4)
        return NodeTextures(
            output: output,
            scratch: [ScratchTexture(size: quarter, format: .r16Float), ScratchTexture(size: input.size, format: .rgba32Float)],
            state: SampleProbeState(width: input.size.width)
        )
    }

    func setQuality(_ level: Int) {
        host.record("probe_quality", level)
    }

    func prepare(device: any MTLDevice) throws {
        host.count("probe_prepare")
        try residency.make(for: device) { try SampleResidency(set: device.makeResidencySet(descriptor: MTLResidencySetDescriptor())) }
    }

    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) {
        host.count("probe_encode")
        host.record("probe_textures", 1)
        host.record("probe_bindings", pass.bindings.count)
        let last = pass.scratch.count - 1
        host.record("probe_scratch", pass.scratch.count * 1000 + (last < 0 ? 0 : pass.scratch[last].width))
        host.record("probe_uniforms", pass.uniformLength)
        host.record("probe_headroom", Int((pass.headroom * 1000).rounded()))
        host.record("probe_state", (pass.state as? SampleProbeState)?.width ?? -1)
        pass.storeFrameInfo()
        // FlowFrameInfo.frame, after the float4 size and float2 textureOffset.
        host.record("probe_frame", pass.uniforms.load(fromByteOffset: 24, as: UInt32.self))
    }

    var residencySet: (any MTLResidencySet)? { residency.value?.set }
}

/// The probe's state for a plan: its input's width.
final class SampleProbeState: Sendable {
    let width: Int

    init(width: Int) {
        self.width = width
    }
}

/// A residency set, which Metal lets any thread use.
struct SampleResidency: @unchecked Sendable {
    let set: any MTLResidencySet
}

final class SampleBrokenNode: SampleNode, Metal4ShaderNode, @unchecked Sendable {
    let descriptor = NodeDescriptor(id: "\(sampleModuleID).broken", hook: .main)

    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        NodeTextures(output: input)
    }

    func prepare(device: any MTLDevice) throws {
        host.count("broken_prepare")
        throw ModuleError(.failed, "broken on purpose")
    }

    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) {}
}
