public import Metal
import Synchronization

/// One compute function of a `Metal4ShaderNode` or `Metal4FilterNode` with its pipeline state and argument table: made
/// by `prepare` and dispatched in `encode` without allocating.
///
/// ```swift
/// let kernel = Metal4ComputeKernel(function: "invert", textures: 2)
/// func prepare(device: any MTLDevice) throws {
///     try kernel.prepare(device: device, library: host.makeShaderLibrary(device: device))
/// }
/// func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) {
///     kernel.dispatch(encoder, size: pass.output) { table in
///         table.setTexture(pass.input.texture.gpuResourceID, index: 0)
///         table.setTexture(pass.output.gpuResourceID, index: 1)
///     }
/// }
/// ```
public final class Metal4ComputeKernel: Sendable {
    public let function: String
    /// Bind counts of its argument table.
    public let textures: Int
    public let buffers: Int
    // Set once and kept until deinit. Not AtomicLazyReference: its load is not inlined and looks up generic metadata on
    // every dispatch, a fifth of an encode.
    private let prepared = Atomic<Unmanaged<Prepared>?>(nil)

    public init(function: String, textures: Int = 0, buffers: Int = 0) {
        self.function = function
        self.textures = textures
        self.buffers = buffers
    }

    deinit {
        prepared.load(ordering: .acquiring)?.release()
    }

    private func loadPrepared() -> Prepared? {
        prepared.load(ordering: .acquiring)?.takeUnretainedValue()
    }

    /// From `Metal4ShaderNode.prepare`, on any thread, possibly concurrently: makes the pipeline state from `library`
    /// once; again for the same device returns at once, without calling `library`. Throws for another device.
    public func prepare(device: any MTLDevice, library: @autoclosure () throws -> any MTLLibrary) throws {
        if loadPrepared() == nil {
            guard let compute = try library().makeFunction(name: function) else {
                throw ModuleError(.failed, "no function \(function) in the library")
            }
            let descriptor = MTL4ArgumentTableDescriptor()
            descriptor.maxTextureBindCount = textures
            descriptor.maxBufferBindCount = buffers
            let made = try Unmanaged.passRetained(Prepared(
                device: device.registryID,
                state: device.makeComputePipelineState(function: compute),
                table: device.makeArgumentTable(descriptor: descriptor)
            ))
            if !prepared.compareExchange(expected: nil, desired: made, ordering: .acquiringAndReleasing).exchanged {
                made.release()
            }
        }
        guard loadPrepared()?.device == device.registryID else { throw ModuleError(.failed, "\(function) was made for another device") }
    }

    /// From `Metal4ShaderNode.encode`: lets `bind` fill the argument table, then dispatches one thread per pixel of
    /// `size`. Does nothing before `prepare`.
    public func dispatch(_ encoder: any MTL4ComputeCommandEncoder, size: any MTLTexture, bind: (any MTL4ArgumentTable) -> Void) {
        dispatch(encoder, width: size.width, height: size.height, bind: bind)
    }

    /// The same for `width` × `height` threads, e.g. for a part of a texture or one thread for several of its pixels.
    public func dispatch(_ encoder: any MTL4ComputeCommandEncoder, width: Int, height: Int, bind: (any MTL4ArgumentTable) -> Void) {
        guard let prepared = loadPrepared() else { return }
        bind(prepared.table)
        encoder.setComputePipelineState(prepared.state)
        encoder.setArgumentTable(prepared.table)
        encoder.dispatchThreads(threadsPerGrid: MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: prepared.group)
    }
}

/// What `prepare` made for one device.
// @unchecked Sendable: immutable; the pipeline state is thread-safe, and only the Render thread uses the table.
private final class Prepared: @unchecked Sendable {
    let device: UInt64
    let state: any MTLComputePipelineState
    let table: any MTL4ArgumentTable
    let group: MTLSize

    init(device: UInt64, state: any MTLComputePipelineState, table: any MTL4ArgumentTable) {
        self.device = device
        self.state = state
        self.table = table
        let width = state.threadExecutionWidth
        group = MTLSize(width: width, height: max(state.maxTotalThreadsPerThreadgroup / width / 2, 1), depth: 1)
    }
}
