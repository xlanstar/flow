import CoreVideo
import FlowMedia
import FlowModuleAPI
import Metal

/// A Frame Graph segment of `Metal4FilterNode`s (docs/architecture/modules.md#metal): the planes of each input frame,
/// viewed in place, go through the nodes in one command buffer into a buffer of the segment's pool (zero-copy).
///
/// One frame at a time, on a queue and residency set of its own; the nodes in between write private textures it keeps.
/// `next()` awaits the GPU through the commit's feedback, so no frame is in flight once it returns, and the textures
/// its caches drop leave the residency set at once.
// @unchecked Sendable: immutable but the encoding state, which only `next()` touches, and the core calls it one at a
// time (`FrameSource`).
final class Metal4FrameSegment: FrameSource, @unchecked Sendable {
    let spec: StreamSpec
    private let input: any FrameSource
    private let nodes: [any Metal4FilterNode]
    /// What node `i` writes, but the last, which writes the output.
    private let intermediates: [SourceTextures]
    private let queue: any MTL4CommandQueue
    private let allocator: any MTL4CommandAllocator
    private let commandBuffer: any MTL4CommandBuffer
    /// The cached input and output textures, and `intermediates`; on `queue`.
    private let residency: any MTLResidencySet
    /// At most `maxHeldFrames` outputs alive at once.
    private let pool: PixelBufferPool
    private let inputs: SurfaceTextureCache<SourceTextures>
    /// Of the pool's buffers, which the GPU writes.
    private let outputs: SurfaceTextureCache<SourceTextures>
    /// Commits so far, each finished by the GPU before `next()` returned.
    private var submitted: UInt64 = 0
    private var residencyChanged = false

    /// What a segment of `nodes` reads: the first one's layouts, or any if it is not a `Metal4FilterNode` (`init`
    /// throws). It holds its input frame only within `next()`.
    static func requirements(for nodes: [any RenderNode]) -> SegmentRequirements {
        SegmentRequirements(pixelFormats: (nodes.first as? any Metal4FilterNode)?.pixelFormats ?? VideoPixelFormat.allCases, heldInputFrames: 0)
    }

    /// Background, may block: prepares each node for the one before's output.
    init(_ nodes: [any RenderNode], input: any FrameSource, maxHeldFrames: Int, context: Metal4Context) throws {
        precondition(maxHeldFrames > 0, "a segment holds at least one output")
        let device = context.device
        var filters: [any Metal4FilterNode] = []
        var outputSpecs: [StreamSpec] = []
        var spec = input.spec
        for node in nodes {
            let id = node.descriptor.id
            guard let filter = node as? any Metal4FilterNode else { throw MetalError.unsupportedSegment("\(id) is not a Metal4FilterNode") }
            guard filter.pixelFormats.contains(spec.pixelFormat) else {
                throw MetalError.unsupportedSegment("\(id) does not read \(spec.pixelFormat)")
            }
            let output = try filter.prepare(input: spec, device: device)
            guard output.frameRate == spec.frameRate else { throw MetalError.unsupportedSegment("\(id) changes the frame rate") }
            filters.append(filter)
            outputSpecs.append(output)
            spec = output
        }
        guard !filters.isEmpty else { throw MetalError.unsupportedSegment("no nodes") }

        let queueDescriptor = MTL4CommandQueueDescriptor()
        queueDescriptor.label = "Flow Frame Graph"
        let residencyDescriptor = MTLResidencySetDescriptor()
        residencyDescriptor.label = "Flow Frame Graph"
        residencyDescriptor.initialCapacity = (2 * SourceTextures.cacheCapacity + filters.count) * SourceTextures.capacity
        guard let queue = try? device.makeMTL4CommandQueue(descriptor: queueDescriptor),
              let allocator = device.makeCommandAllocator(),
              let commandBuffer = device.makeCommandBuffer(),
              let residency = try? device.makeResidencySet(descriptor: residencyDescriptor)
        else { throw MetalError.commandQueueCreation }
        intermediates = try outputSpecs.dropLast().map { spec throws(MetalError) in try Self.makePlanes(spec, device: device) }
        for planes in intermediates {
            planes.forEach { residency.addAllocation($0) }
        }
        residency.commit()
        queue.addResidencySet(residency)
        do {
            pool = try PixelBufferPool(spec, allocationThreshold: maxHeldFrames)
        } catch {
            throw MetalError.unsupportedSegment(error.description)
        }
        self.spec = spec
        self.input = input
        self.nodes = filters
        self.queue = queue
        self.allocator = allocator
        self.commandBuffer = commandBuffer
        self.residency = residency
        inputs = SurfaceTextureCache(device: device)
        outputs = SurfaceTextureCache(device: device, usage: [.shaderRead, .shaderWrite])
    }

    /// The next input frame through the nodes; `nil` at the end of the generation.
    func next() async throws -> VideoFrame? {
        guard let frame = try await input.next() else { return nil }
        let inputSpec = input.spec
        let source = frame.pixelBuffer
        let size = PixelSize(width: CVPixelBufferGetWidth(source), height: CVPixelBufferGetHeight(source))
        guard VideoPixelFormat(cvPixelFormat: CVPixelBufferGetPixelFormatType(source)) == inputSpec.pixelFormat, size == inputSpec.size else {
            throw MetalError.unsupportedSegment("input changed from \(inputSpec.pixelFormat) \(inputSpec.size.width)×\(inputSpec.size.height)")
        }
        let target = try await outputBuffer()
        var transient: [any MTLTexture] = []
        guard let planes = textures(source, in: inputs, transient: &transient),
              let output = textures(target, in: outputs, transient: &transient)
        else { throw MetalError.surfaceCreation }
        try encode(planes, into: output)
        try await commit()
        // The GPU read and wrote them until now; the input's decoder must not reuse it before.
        withExtendedLifetime(frame) {}
        for texture in transient {
            residency.removeAllocation(texture)
            residencyChanged = true
        }
        return VideoFrame(
            pixelBuffer: target,
            pts: frame.pts,
            duration: frame.duration,
            color: spec.color == inputSpec.color ? frame.color : spec.color,
            geometry: spec.geometry == inputSpec.geometry ? frame.geometry : spec.geometry,
            generation: frame.generation,
            fields: frame.fields
        )
    }

    /// No state between frames; `FlowGraph` resets the input itself.
    func reset() {}

    /// A free output buffer, waiting while downstream holds the pool's allocation threshold. CoreVideo does not tell
    /// when one is released, so it polls, as `VapourSynthSegment` does.
    private func outputBuffer() async throws -> CVPixelBuffer {
        while true {
            switch pool.makeBuffer() {
            case .buffer(let buffer): return buffer
            case .exhausted: try await Task.sleep(for: .milliseconds(1))
            case .failed(let status): throw MetalError.unsupportedSegment("output buffer: \(status)")
            }
        }
    }

    /// `buffer`'s planes from `cache`, used by the next commit; textures not cached go in `transient`, to leave the
    /// residency set once it finishes. Every earlier commit finished, so textures the cache drops leave it now.
    private func textures(
        _ buffer: CVPixelBuffer,
        in cache: SurfaceTextureCache<SourceTextures>,
        transient: inout [any MTLTexture]
    ) -> SourceTextures? {
        let found = cache.textures(
            for: buffer,
            frame: submitted + 1,
            completed: submitted,
            created: { texture in
                residency.addAllocation(texture)
                residencyChanged = true
            },
            evicted: { texture in
                residency.removeAllocation(texture)
                residencyChanged = true
            }
        )
        guard let (textures, isTransient) = found else { return nil }
        if isTransient { textures.forEach { transient.append($0) } }
        return textures
    }

    /// The nodes in order in one compute encoder, each after the one before.
    private func encode(_ input: SourceTextures, into output: SourceTextures) throws(MetalError) {
        allocator.reset()
        commandBuffer.beginCommandBuffer(allocator: allocator)
        for node in nodes {
            if let set = node.residencySet { commandBuffer.useResidencySet(set) }
        }
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            commandBuffer.endCommandBuffer()
            throw .encoderCreation
        }
        var planes = input
        for (index, node) in nodes.enumerated() {
            if index > 0 { encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device) }
            let written = index < intermediates.count ? intermediates[index] : output
            node.encode(encoder, pass: Metal4FramePass(input: Metal4FramePlanes(planes: planes), output: Metal4FramePlanes(planes: written)))
            planes = written
        }
        encoder.endEncoding()
        commandBuffer.endCommandBuffer()
    }

    /// Commits the encoded frame and awaits the GPU, without blocking a thread (docs/architecture/engine.md#thread-classes).
    private func commit() async throws(MetalError) {
        if residencyChanged {
            residency.commit()
            residencyChanged = false
        }
        submitted += 1
        let options = MTL4CommitOptions()
        let failure: String? = await withCheckedContinuation { continuation in
            options.addFeedbackHandler { feedback in
                continuation.resume(returning: feedback.error.map { String(describing: $0) })
            }
            queue.commit([commandBuffer], options: options)
        }
        if let failure { throw .gpuFailed(failure) }
    }

    /// Private textures for the planes of a picture of `spec`.
    private static func makePlanes(_ spec: StreamSpec, device: any MTLDevice) throws(MetalError) -> SourceTextures {
        let format = spec.pixelFormat
        let planes = try (0..<format.planeLayout.planeCount).map { plane throws(MetalError) -> any MTLTexture in
            let size = format.planeSize(plane, for: spec.size)
            guard let pixelFormat = MTLPixelFormat(components: format.planeLayout.components(ofPlane: plane), bytes: format.bytesPerSample)
            else { throw .unsupportedSegment("no texture format for \(format) plane \(plane)") }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: pixelFormat,
                width: size.width,
                height: size.height,
                mipmapped: false
            )
            descriptor.storageMode = .private
            descriptor.usage = [.shaderRead, .shaderWrite]
            guard let texture = device.makeTexture(descriptor: descriptor) else { throw .surfaceCreation }
            return texture
        }
        return SourceTextures(planes, format: format)
    }
}
