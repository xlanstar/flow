import Darwin
import FlowModuleABI
public import FlowModuleSDK
import Foundation
public import Metal

/// A `FlowDisplayNode` of runtime `metal4` the module registered, read as Flow reads it. Its `destroy` runs on the main
/// thread, as in Flow.
public final class TestDisplayNode: @unchecked Sendable {
    // @unchecked Sendable: immutable; the ABI lets the node's functions run on the threads it names.
    public let id: String
    /// What Flow read from the descriptor's JSON.
    public let descriptor: NodeDescriptor
    private let node: ModuleObject<FlowDisplayNode>
    private let metal4: FlowMetal4Node

    /// Reads `vtable`'s strings and runtime interface, valid only during registration.
    init(id: String, vtable: FlowDisplayNode, capabilities: Set<String>, lifetime: ModuleLifetime) throws(ModuleError) {
        let descriptor = try NodeDescriptor(id: id, json: vtable.descriptor.string)
        let runtime = vtable.runtime.string
        guard runtime == FLOW_RUNTIME_METAL4 else { throw ModuleError(.incompatible, "runtime \(runtime) is unknown") }
        guard capabilities.contains(FLOW_CAP_DISPLAY_NODE_METAL4) else {
            throw ModuleError(.incompatible, "\(FLOW_CAP_DISPLAY_NODE_METAL4) is not used by both Flow and the module")
        }
        guard let interface = vtable.runtime_interface else { throw ModuleError(.failed, "FlowDisplayNode.runtime_interface is missing") }
        let metal4 = FlowMetal4Node(reading: interface.assumingMemoryBound(to: FlowMetal4Node.self))
        try require([
            ("configure", vtable.configure != nil), ("set_quality", descriptor.qualityLevels == 1 || vtable.set_quality != nil),
        ], in: "FlowDisplayNode")
        try require([("prepare", metal4.prepare != nil), ("encode", metal4.encode != nil)], in: "FlowMetal4Node")
        self.id = id
        self.descriptor = descriptor
        node = ModuleObject(vtable, lifetime: lifetime)
        self.metal4 = metal4
    }

    deinit {
        guard pthread_main_np() == 0 else { return }
        let node = node
        DispatchQueue.main.async { withExtendedLifetime(node) {} }
    }

    /// As Flow does when the graph compiles, on the main thread.
    public func configure(input: NodeSpec, context: NodeContext) throws(ModuleError) -> NodeSpec {
        let vtable = node.vtable
        var spec = input.abi
        var output = FlowNodeSpec.empty()
        try checked { error in
            withFlowStr(context.abiJSON) { vtable.configure?(vtable.ctx, &spec, $0, &output, error) ?? FLOW_ERROR_FAILED }
        }
        return try NodeSpec(output)
    }

    public func setQuality(_ level: Int) {
        node.vtable.set_quality?(node.vtable.ctx, Int32(clamping: level))
    }

    public func prepare(device: any MTLDevice) throws(ModuleError) {
        let ctx = node.vtable.ctx
        try checked { metal4.prepare?(ctx, device, $0) ?? FLOW_ERROR_FAILED }
    }

    /// The node's own resources, after `prepare`.
    public var residencySet: (any MTLResidencySet)? {
        metal4.residency_set?(node.vtable.ctx)
    }

    /// Whether this Mac runs Metal 4, which `run` needs; skip GPU tests with `.enabled(if: TestDisplayNode.supportsMetal4)`.
    public static var supportsMetal4: Bool {
        MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) == true
    }

    /// Runs the node's pass once on the GPU, as Flow does for a frame: `prepare` on the system's default device, then
    /// `encode` from `input` to a new shared texture of `output`, which it returns once the GPU finished. `frameInfo` is
    /// the `FlowFrameInfo` Flow passes, of any length. Throws `.incompatible` without Metal 4.
    public func run(
        input: Metal4NodeTexture,
        output: NodeSpec,
        bindings: [Metal4NodeTexture] = [],
        headroom: Double = 1,
        frameInfo: [UInt8] = []
    ) throws(ModuleError) -> any MTLTexture {
        let gpu = try GPUPass()
        try prepare(device: gpu.device)
        let target = try gpu.texture(output)
        let textures = [input.texture, target] + bindings.map(\.texture)
        try gpu.run(resident: textures, residencySet: residencySet) { encoder in
            let abiBindings = bindings.map(\.abi)
            abiBindings.withUnsafeBufferPointer { textures in
                let pointers = (0..<textures.count).map { textures.baseAddress.map(UnsafePointer.init)?.advanced(by: $0) }
                pointers.withUnsafeBufferPointer { pointers in
                    frameInfo.withUnsafeBytes { frameInfo in
                        var pass = FlowMetal4NodePass.empty()
                        pass.input = .passUnretained(input.texture)
                        pass.input_offset_x = input.offset.x
                        pass.input_offset_y = input.offset.y
                        pass.input_multiplier = input.multiplier
                        pass.bindings = pointers.baseAddress
                        pass.binding_count = UInt32(pointers.count)
                        pass.output = .passUnretained(target)
                        pass.uniforms = gpu.uniforms.contents()
                        pass.uniform_address = gpu.uniforms.gpuAddress
                        pass.uniform_length = UInt32(gpu.uniforms.length)
                        pass.headroom = headroom
                        pass.frame_info = frameInfo.baseAddress
                        pass.frame_info_length = UInt32(frameInfo.count)
                        metal4.encode?(node.vtable.ctx, encoder, &pass)
                    }
                }
            }
        }
        return target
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

/// One command buffer on a queue of its own, as Flow's for a frame.
private struct GPUPass {
    /// Bytes of uniforms Flow gives a node.
    static let uniformLength = 256

    let device: any MTLDevice
    let uniforms: any MTLBuffer

    init() throws(ModuleError) {
        guard let device = MTLCreateSystemDefaultDevice(), device.supportsFamily(.metal4),
              let uniforms = device.makeBuffer(length: Self.uniformLength, options: .storageModeShared)
        else { throw ModuleError(.incompatible, "no Metal 4 GPU") }
        self.device = device
        self.uniforms = uniforms
    }

    func texture(_ spec: NodeSpec) throws(ModuleError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: spec.pixelFormat.metal, width: spec.size.width, height: spec.size.height, mipmapped: false
        )
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw ModuleError(.failed, "cannot make the output") }
        return texture
    }

    /// Runs `encode` in one compute encoder with `resident` and `residencySet` resident, and waits for the GPU.
    func run(
        resident: [any MTLTexture],
        residencySet: (any MTLResidencySet)?,
        _ encode: (any MTL4ComputeCommandEncoder) -> Void
    ) throws(ModuleError) {
        guard let queue = device.makeMTL4CommandQueue(),
              let allocator = device.makeCommandAllocator(),
              let commandBuffer = device.makeCommandBuffer(),
              let event = device.makeSharedEvent(),
              let residency = try? device.makeResidencySet(descriptor: MTLResidencySetDescriptor())
        else { throw ModuleError(.failed, "cannot make a command queue") }
        residency.addAllocations(resident + [uniforms])
        residency.commit()
        commandBuffer.beginCommandBuffer(allocator: allocator)
        commandBuffer.useResidencySet(residency)
        if let residencySet { commandBuffer.useResidencySet(residencySet) }
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw ModuleError(.failed, "cannot make an encoder") }
        encode(encoder)
        encoder.endEncoding()
        commandBuffer.endCommandBuffer()
        queue.commit([commandBuffer])
        queue.signalEvent(event, value: 1)
        guard event.wait(untilSignaledValue: 1, timeoutMS: 10_000) else { throw ModuleError(.failed, "the GPU timed out") }
    }
}
