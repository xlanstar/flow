import CoreVideo
import FlowMedia
public import FlowModuleAPI
import IOSurface
import Metal

/// Draws single frames into new IOSurfaces for seek bar thumbnails (docs/architecture/engine.md#thumbnails).
///
/// Apart from every presenter: its own queue, residency set, uniforms, and pass memory; it shares the pipeline states,
/// and encodes through `DisplayEncoder` as presenters do. Not counted in `FlowMetrics`, which measures playback. Blocks
/// until the GPU finishes, so never on the data plane.
// @unchecked Sendable: made on one thread and used by one caller at a time (`ImageRenderer.render`).
final class Metal4ImageRenderer: ImageRenderer, @unchecked Sendable {
    private let context: Metal4Context
    private let queue: any MTL4CommandQueue
    private let allocator: any MTL4CommandAllocator
    private let bindings: DisplayEncoder.Bindings
    private let residency: any MTLResidencySet
    private let event: any MTLSharedEvent
    private let passMemory: PassMemoryPool
    private let planeDescriptor = SourceTextures.makeDescriptor()
    private var submitted: UInt64 = 0
    /// The last plan's encoder; thumbnails of one media share a plan.
    private var compiled: (plan: DisplayPlan, encoder: DisplayEncoder)?

    static let timeoutMilliseconds: UInt64 = 1000

    init(context: Metal4Context) throws(MetalError) {
        let device = context.device
        let queueDescriptor = MTL4CommandQueueDescriptor()
        queueDescriptor.label = "Flow thumbnails"
        let residencyDescriptor = MTLResidencySetDescriptor()
        residencyDescriptor.label = "Flow thumbnails"
        residencyDescriptor.initialCapacity = SourceTextures.capacity + 2
        guard let queue = try? device.makeMTL4CommandQueue(descriptor: queueDescriptor),
              let allocator = device.makeCommandAllocator(),
              let uniforms = device.makeBuffer(length: DisplayEncoder.uniformStride, options: .storageModeShared),
              let residency = try? device.makeResidencySet(descriptor: residencyDescriptor),
              let event = device.makeSharedEvent()
        else { throw .commandQueueCreation }
        let table = try DisplayEncoder.makeArgumentTable(device: device)
        residency.addAllocation(uniforms)
        residency.commit()
        queue.addResidencySet(residency)
        self.context = context
        self.queue = queue
        self.allocator = allocator
        bindings = DisplayEncoder.Bindings(table: table, uniforms: uniforms, offset: 0)
        self.residency = residency
        self.event = event
        passMemory = PassMemoryPool(device: device, framesInFlight: 1)
    }

    deinit {
        _ = event.wait(untilSignaledValue: submitted, timeoutMS: Self.timeoutMilliseconds)
    }

    func render(_ frame: VideoFrame, plan: DisplayPlan) throws -> RenderedImage {
        let encoder = try compile(plan)
        let pixelBuffer = frame.pixelBuffer
        guard let surface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue(),
              let source = SourceTextures.make(surface, of: pixelBuffer, device: context.device, descriptor: planeDescriptor),
              source.format == encoder.program.pixelFormat
        else {
            throw MetalError.unsupportedPlan("frame \(CVPixelBufferGetPixelFormatType(pixelBuffer)) for \(encoder.program.pixelFormat)")
        }
        let size = plan.output.size
        let output = try SurfaceTexture.makeSurface(size: size, pixelFormat: plan.output.pixelFormat, counted: false)
        // The compositor reads the color space from the surface, as it does a layer's (docs/architecture/rendering.md#output-color).
        if let colorSpace = try LayerFormat(plan.output.color).colorSpace, let properties = colorSpace.copyPropertyList() {
            IOSurfaceSetValue(output, kIOSurfaceColorSpace, properties)
        }
        let target = try SurfaceTexture.makeTexture(
            device: context.device,
            surface: output,
            size: size,
            pixelFormat: plan.output.pixelFormat,
            counted: false
        )

        source.forEach { residency.addAllocation($0) }
        residency.addAllocation(target)
        residency.commit()
        defer {
            source.forEach { residency.removeAllocation($0) }
            residency.removeAllocation(target)
            residency.commit()
        }
        try draw(source, into: target, with: encoder)
        return RenderedImage(contents: output, size: size, byteCount: IOSurfaceGetAllocSize(output))
    }

    private func draw(_ source: SourceTextures, into target: any MTLTexture, with encoder: DisplayEncoder) throws {
        var encoder = encoder
        // A new one per image, which costs little beside the wait: a reused one may have seen a heap since freed
        // (`FrameSubmitter.releaseRetiredMemory`).
        guard let commandBuffer = context.device.makeCommandBuffer() else { throw MetalError.commandQueueCreation }
        allocator.reset()
        commandBuffer.beginCommandBuffer(allocator: allocator)
        // Each render waits for the GPU, so the command buffer is enough.
        if let memory = encoder.resources?.memory { commandBuffer.useResidencySet(memory.residencySet) }
        let encoded = encoder.encode(source, overlay: nil, into: target, commandBuffer: commandBuffer, bindings: bindings)
        commandBuffer.endCommandBuffer()
        guard encoded != nil else { throw MetalError.commandQueueCreation }
        queue.commit([commandBuffer], options: MTL4CommitOptions())
        submitted += 1
        queue.signalEvent(event, value: submitted)
        guard event.wait(untilSignaledValue: submitted, timeoutMS: Self.timeoutMilliseconds) else {
            throw MetalError.timedOut
        }
    }

    private func compile(_ plan: DisplayPlan) throws -> DisplayEncoder {
        if let compiled, compiled.plan == plan { return compiled.encoder }
        let encoder = try DisplayEncoder(plan, context: context, pool: passMemory)
        compiled = (plan, encoder)
        return encoder
    }
}
