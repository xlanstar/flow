import CoreVideo
import FlowMedia
import FlowModuleAPI
import Metal

/// A group of `Metal4FilterNode`s of a Frame Graph segment (docs/architecture/modules.md#metal): the planes of its input
/// frames, viewed in place, go through the nodes in one command buffer per output into a buffer of the group's pool
/// (zero-copy).
///
/// Only the first node of a group may read a window or raise the frame rate, so what a window holds are always frames in
/// IOSurfaces, and a command buffer encodes a node at most once. A segment is a chain of groups, each the input of the
/// next; `make` returns the last. `FrameTimeline` says which frames an output reads and when it is.
///
/// One output at a time, on a queue the groups share and a residency set of the group's own; the nodes in between write
/// private textures it keeps. `next()` awaits the GPU through the commit's feedback, so no frame is in flight once it
/// returns, and the textures its caches drop leave the residency set at once.
// @unchecked Sendable: immutable but the timeline and the encoding state, which only `next()` and `reset` touch, and the
// core calls them one at a time (`FrameSource`).
final class Metal4FrameSegment: FrameSource, @unchecked Sendable {
    let spec: StreamSpec
    private let input: any FrameSource
    /// The group before, which `input` is; `nil` for the segment's first.
    private let previous: Metal4FrameSegment?
    private let nodes: [any Metal4FilterNode]
    /// The first node's.
    private let window: FrameWindow
    /// The output's picture is the input's but for what the nodes draw, so an input frame may stand in for an output.
    private let keepsPicture: Bool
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
    let outputs: SurfaceTextureCache<SourceTextures>
    /// Holds the input frames.
    private var timeline: FrameTimeline<VideoFrame>
    /// Commits so far, each finished by the GPU before `next()` returned.
    private(set) var submitted: UInt64 = 0
    private var residencyChanged = false

    /// What a segment of `nodes` reads: the first one's layouts, or any if it is not a `Metal4FilterNode` (`make`
    /// throws). Without windows it holds its input frame only within `next()`.
    static func requirements(for nodes: [any RenderNode]) -> SegmentRequirements {
        let filters = nodes.compactMap { $0 as? any Metal4FilterNode }
        return SegmentRequirements(
            pixelFormats: (nodes.first as? any Metal4FilterNode)?.pixelFormats ?? VideoPixelFormat.allCases,
            heldInputFrames: filters.map(\.window.heldFrames).reduce(0, +)
        )
    }

    /// Nodes of one group, and what each writes.
    private struct Group {
        let input: StreamSpec
        var nodes: [any Metal4FilterNode]
        var outputs: [StreamSpec]

        /// Of the first node.
        var window: FrameWindow { nodes[0].window }
    }

    /// Background, may block: prepares each node for the one before's output, and returns the last of their groups.
    static func make(_ nodes: [any RenderNode], input: any FrameSource, maxHeldFrames: Int, device: any MTLDevice) throws -> Metal4FrameSegment {
        precondition(maxHeldFrames > 0, "a segment holds at least one output")
        let groups = try prepare(nodes, input: input.spec, device: device)
        let queueDescriptor = MTL4CommandQueueDescriptor()
        queueDescriptor.label = "Flow Frame Graph"
        guard let queue = try? device.makeMTL4CommandQueue(descriptor: queueDescriptor) else { throw MetalError.commandQueueCreation }

        // As `VideoFrameBudget`: a group may pass its input frames on, so the one before has those the next may hold too.
        var heldFrames = [maxHeldFrames]
        for group in groups.dropFirst().reversed() {
            heldFrames.insert(heldFrames[0] + group.window.heldFrames + 1, at: 0)
        }
        var last: Metal4FrameSegment?
        for (group, heldFrames) in zip(groups, heldFrames) {
            last = try Metal4FrameSegment(group, input: last ?? input, previous: last, maxHeldFrames: heldFrames, queue: queue, device: device)
        }
        guard let last else { throw MetalError.unsupportedSegment("no nodes") }
        return last
    }

    /// Prepares each node for the one before's output; a node that reads a window or changes the times starts a group.
    private static func prepare(_ nodes: [any RenderNode], input: StreamSpec, device: any MTLDevice) throws -> [Group] {
        var groups: [Group] = []
        var spec = input
        for node in nodes {
            let id = node.descriptor.id
            guard let filter = node as? any Metal4FilterNode else { throw MetalError.unsupportedSegment("\(id) is not a Metal4FilterNode") }
            guard filter.pixelFormats.contains(spec.pixelFormat) else {
                throw MetalError.unsupportedSegment("\(id) does not read \(spec.pixelFormat)")
            }
            guard filter.window.isSupported else {
                throw MetalError.unsupportedSegment("\(id) reads more than \(FrameWindow.maximum) frames before or after")
            }
            var output = try filter.prepare(input: spec, device: device)
            let isRetimed = output.frameRate != spec.frameRate
            if isRetimed { try checkRate(of: output, input: spec, window: filter.window, id: id) }
            // Retimed frames leave the grid, as the core has it for whole segments.
            output.timeGrid = isRetimed ? nil : spec.timeGrid
            if isRetimed || filter.window != .single || filter.passesInputFrames || groups.isEmpty {
                groups.append(Group(input: spec, nodes: [filter], outputs: [output]))
            } else {
                groups[groups.count - 1].nodes.append(filter)
                groups[groups.count - 1].outputs.append(output)
            }
            spec = output
        }
        return groups
    }

    /// Throws unless `FrameTimeline` can output at the rate of node `id`'s `output`, another than `input`'s.
    private static func checkRate(of output: StreamSpec, input: StreamSpec, window: FrameWindow, id: String) throws(MetalError) {
        guard let rate = output.frameRate, let inputRate = input.frameRate else {
            throw .unsupportedSegment("\(id) changes the frame rate from or to an unknown one")
        }
        guard rate.frameDuration < inputRate.frameDuration else { throw .unsupportedSegment("\(id) lowers the frame rate") }
        guard window.after > 0 else { throw .unsupportedSegment("\(id) raises the frame rate but does not read the next frame") }
    }

    private init(
        _ group: Group,
        input: any FrameSource,
        previous: Metal4FrameSegment?,
        maxHeldFrames: Int,
        queue: any MTL4CommandQueue,
        device: any MTLDevice
    ) throws(MetalError) {
        guard let spec = group.outputs.last else { throw .unsupportedSegment("no nodes") }
        let outputCapacity = maxHeldFrames + 1
        let residencyDescriptor = MTLResidencySetDescriptor()
        residencyDescriptor.label = "Flow Frame Graph"
        residencyDescriptor.initialCapacity = (SourceTextures.cacheCapacity + outputCapacity + group.nodes.count) * SourceTextures.capacity
        guard let allocator = device.makeCommandAllocator(),
              let commandBuffer = device.makeCommandBuffer(),
              let residency = try? device.makeResidencySet(descriptor: residencyDescriptor)
        else { throw .commandQueueCreation }
        intermediates = try group.outputs.dropLast().map { spec throws(MetalError) in try Self.makePlanes(spec, device: device) }
        for planes in intermediates {
            planes.forEach { residency.addAllocation($0) }
        }
        residency.commit()
        queue.addResidencySet(residency)
        do {
            pool = try PixelBufferPool(spec, allocationThreshold: maxHeldFrames)
        } catch {
            throw .unsupportedSegment(error.description)
        }
        self.spec = spec
        self.input = input
        self.previous = previous
        nodes = group.nodes
        window = group.window
        keepsPicture = spec.hasPicture(of: group.input)
        self.queue = queue
        self.allocator = allocator
        self.commandBuffer = commandBuffer
        self.residency = residency
        inputs = SurfaceTextureCache(device: device)
        outputs = SurfaceTextureCache(device: device, capacity: outputCapacity, usage: [.shaderRead, .shaderWrite])
        timeline = FrameTimeline(
            window: group.window,
            passesInputFrames: group.nodes[0].passesInputFrames && group.outputs[0].hasPicture(of: group.input),
            input: group.input,
            output: spec.frameRate
        )
    }

    /// The next output; `nil` at the end of the generation.
    func next() async throws -> VideoFrame? {
        while true {
            switch timeline.next() {
            case .end:
                return nil
            case .pull:
                guard let frame = try await input.next() else {
                    timeline.endInput()
                    continue
                }
                try check(frame)
                timeline.append(frame, pts: frame.pts, duration: frame.duration, repeatedFields: frame.fields.repeatedFields)
            case .output(let output):
                let frame = try await draw(output)
                // The GPU read its input until now; the decoder must not reuse it before.
                timeline.finishOutput()
                return frame
            }
        }
    }

    func reset() {
        reset(landing: nil)
    }

    /// Resets the groups, first to last, but not the segment's input, which the core resets itself.
    func reset(landing: Int64?) {
        previous?.reset(landing: nil)
        timeline.reset(landing: landing)
    }

    /// Throws if `frame` is not of the input's spec.
    private func check(_ frame: VideoFrame) throws(MetalError) {
        let spec = input.spec
        let buffer = frame.pixelBuffer
        let size = PixelSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        guard VideoPixelFormat(cvPixelFormat: CVPixelBufferGetPixelFormatType(buffer)) == spec.pixelFormat, size == spec.size else {
            throw .unsupportedSegment("input changed from \(spec.pixelFormat) \(spec.size.width)×\(spec.size.height)")
        }
    }

    /// `output`'s frame: the current input frame itself where that will do, else one the nodes write.
    private func draw(_ output: FrameTimeline<VideoFrame>.Output) async throws -> VideoFrame {
        let current = timeline.frame(0).frame
        // Nodes after one that passes the frame still run on it.
        if (output.isInputFrame && nodes.count == 1) || (output.isSkippable && keepsPicture) {
            return makeFrame(current.pixelBuffer, output, from: current)
        }
        let target = try await outputBuffer()
        if !output.isSkippable {
            var transient: [any MTLTexture] = []
            try encode(output, into: target, transient: &transient)
            try await commit()
            for texture in transient {
                residency.removeAllocation(texture)
                residencyChanged = true
            }
        }
        return makeFrame(target, output, from: current)
    }

    /// `buffer` at `output`'s time; what the nodes leave unchanged is `current`'s.
    private func makeFrame(_ buffer: CVPixelBuffer, _ output: FrameTimeline<VideoFrame>.Output, from current: VideoFrame) -> VideoFrame {
        let inputSpec = input.spec
        return VideoFrame(
            pixelBuffer: buffer,
            pts: output.pts,
            duration: output.duration,
            color: spec.color == inputSpec.color ? current.color : spec.color,
            geometry: spec.geometry == inputSpec.geometry ? current.geometry : spec.geometry,
            generation: current.generation,
            // A retimed frame's duration does not count fields.
            fields: spec.frameRate == inputSpec.frameRate ? current.fields : .progressive
        )
    }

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

    /// The nodes in order in one compute encoder, each after the one before, from the frames of `output`'s window into
    /// `target`; textures not cached go in `transient`.
    private func encode(
        _ output: FrameTimeline<VideoFrame>.Output,
        into target: CVPixelBuffer,
        transient: inout [any MTLTexture]
    ) throws(MetalError) {
        // The first node passes the frame, so the others start from it.
        let skipped = output.isInputFrame ? 1 : 0
        let window = skipped > 0 ? .single : window
        var frames: [Metal4WindowFrame] = []
        for offset in -window.before...window.after {
            let entry = timeline.frame(offset)
            guard let planes = textures(entry.frame.pixelBuffer, in: inputs, transient: &transient) else { throw .surfaceCreation }
            frames.append(Metal4WindowFrame(planes: Metal4FramePlanes(planes: planes), index: entry.index))
        }
        guard let target = textures(target, in: outputs, transient: &transient) else { throw .surfaceCreation }

        allocator.reset()
        commandBuffer.beginCommandBuffer(allocator: allocator)
        for node in nodes.dropFirst(skipped) {
            if let set = node.residencySet { commandBuffer.useResidencySet(set) }
        }
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            commandBuffer.endCommandBuffer()
            throw .encoderCreation
        }
        var planes = frames[window.before].planes
        for (index, node) in nodes.enumerated().dropFirst(skipped) {
            if index > skipped { encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device) }
            let written = Metal4FramePlanes(planes: index < intermediates.count ? intermediates[index] : target)
            let pass = index == 0
                ? Metal4FramePass(frames: frames, current: window.before, output: written, position: output.position)
                : Metal4FramePass(input: planes, index: output.index, output: written)
            node.encode(encoder, pass: pass)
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

extension FrameWindow {
    /// Input frames a segment holds for it (`SegmentRequirements.heldInputFrames`): without neighbors, the current one
    /// is only held within `next()`.
    fileprivate var heldFrames: Int { self == .single ? 0 : before + after + 1 }

    fileprivate var isSupported: Bool { (0...Self.maximum).contains(before) && (0...Self.maximum).contains(after) }
}

extension StreamSpec {
    /// Whether it differs from `other` only in when its frames are.
    fileprivate func hasPicture(of other: Self) -> Bool {
        var spec = self
        spec.frameRate = other.frameRate
        spec.timeGrid = other.timeGrid
        return spec == other
    }
}
