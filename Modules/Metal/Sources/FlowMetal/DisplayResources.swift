import FlowMedia
import FlowModuleAPI
import Metal

/// Memory that plans with more than one pass share across a connection's pipelines
/// (docs/architecture/rendering.md#displayruntime): one placement heap for the texture table and the kept `OUTPUT`,
/// a uniform buffer with a region per pass and frame in flight, and a residency set holding both, which the frames that
/// use it make resident on their queue. `PassMemoryPool` makes a new one whenever either allocation changes.
// @unchecked Sendable: immutable; the GPU reads the heap, the CPU writes only uniform regions of frames not in flight.
final class PassMemory: @unchecked Sendable {
    let heap: any MTLHeap
    let uniforms: any MTLBuffer
    let framesInFlight: Int
    let residencySet: any MTLResidencySet

    init(heap: any MTLHeap, uniforms: any MTLBuffer, framesInFlight: Int, device: any MTLDevice) throws(MetalError) {
        let descriptor = MTLResidencySetDescriptor()
        descriptor.label = "Flow display passes"
        descriptor.initialCapacity = 2
        guard let residencySet = try? device.makeResidencySet(descriptor: descriptor) else { throw .commandQueueCreation }
        residencySet.addAllocation(heap)
        residencySet.addAllocation(uniforms)
        residencySet.commit()
        self.heap = heap
        self.uniforms = uniforms
        self.framesInFlight = framesInFlight
        self.residencySet = residencySet
    }
}

/// The `PassMemory` a connection's pipelines draw with (docs/architecture/rendering.md#displayruntime); control plane
/// only. Each plan reuses the heap and the uniform buffer while they fit, so a window resize or a color adjustment
/// does not allocate them again.
final class PassMemoryPool {
    let framesInFlight: Int
    private let device: any MTLDevice
    /// The latest plan's; `nil` after a one-pass plan, or `release`.
    private(set) var memory: PassMemory?

    init(device: any MTLDevice, framesInFlight: Int) {
        self.device = device
        self.framesInFlight = framesInFlight
    }

    /// `plan`'s textures and uniform regions in the pool's memory, reused or made anew; `nil` for one pass, which
    /// needs none and releases the memory. `uniformRegions` per frame; `nodes` as `DisplayResources.nodes`.
    func resources(
        for plan: DisplayPlan,
        uniformRegions: Int,
        nodes: [RunnableNode],
        states: [(any NodeState)?]
    ) throws(MetalError) -> DisplayResources? {
        guard plan.passes.count > 1 else {
            memory = nil
            return nil
        }
        let layout = try DisplayResources.Layout(plan, device: device)
        let uniformBytes = DisplayEncoder.uniformStride * uniformRegions * framesInFlight
        let heap = if let kept = memory?.heap, Self.reuses(kept.size, need: layout.heapBytes) {
            kept
        } else {
            try makeHeap(layout.heapBytes)
        }
        let uniforms = if let kept = memory?.uniforms, Self.reuses(kept.length, need: uniformBytes) {
            kept
        } else {
            try makeUniforms(uniformBytes)
        }
        let memory = if let memory, memory.heap === heap, memory.uniforms === uniforms {
            memory
        } else {
            try PassMemory(heap: heap, uniforms: uniforms, framesInFlight: framesInFlight, device: device)
        }
        let resources = try DisplayResources(plan, layout: layout, memory: memory, nodes: nodes, states: states)
        self.memory = memory
        return resources
    }

    /// Once no pipeline draws: frames still in flight keep what they use.
    func release() {
        memory = nil
    }

    /// An allocation of `capacity` bytes serves a plan needing `need` while it fits and is at most twice as large: a
    /// window resize changes the sizes every step, and a heap kept from a larger window would hold memory the plan no
    /// longer uses.
    static func reuses(_ capacity: Int, need: Int) -> Bool {
        need <= capacity && capacity <= 2 * need
    }

    private func makeHeap(_ bytes: Int) throws(MetalError) -> any MTLHeap {
        let descriptor = MTLHeapDescriptor()
        descriptor.type = .placement
        descriptor.storageMode = .private
        descriptor.hazardTrackingMode = .untracked
        descriptor.size = bytes
        guard let heap = device.makeHeap(descriptor: descriptor) else { throw .commandQueueCreation }
        heap.label = "Flow display textures"
        return heap
    }

    private func makeUniforms(_ bytes: Int) throws(MetalError) -> any MTLBuffer {
        guard let buffer = device.makeBuffer(length: bytes, options: .storageModeShared) else { throw .commandQueueCreation }
        buffer.label = "Flow display pass uniforms"
        return buffer
    }
}

/// A plan with more than one pass in its `PassMemory` (docs/architecture/rendering.md#displayruntime): the texture
/// table placed in the heap, where textures whose lifetimes do not overlap share memory, and the kept `OUTPUT`
/// (`DisplayPlan.writesOutput`) beside them for every pass.
///
/// Each frame that uses it holds it (`FrameSlot.resources`) until the GPU finishes, so a pipeline released on the
/// Render thread never frees memory the GPU still reads. Holds the plan's nodes and their states for the same reason; a
/// plan of one pass has neither but samplers, whose states the GPU never reads.
// @unchecked Sendable: immutable after init.
final class DisplayResources: @unchecked Sendable {
    /// `DisplayPlan.textures`, in order.
    let textures: [any MTLTexture]
    /// Each node's `NodePass.scratch`, by `DisplayStep.Node.index`; alive only during its pass, so they alias the rest.
    let scratch: [[any MTLTexture]]
    let keptOutput: (any MTLTexture)?
    let memory: PassMemory
    let nodes: [RunnableNode]
    let states: [(any NodeState)?]
    /// The nodes' own sets, which each frame marks resident on its command buffer: a node may leave a plan and come
    /// back in a later one, so unlike `memory` they cannot be retired from the queue for good.
    let nodeResidencySets: [any MTLResidencySet]
    /// Bytes the plan uses of the heap, and of the textures had each its own memory.
    let heapBytes: Int
    let textureBytes: Int

    var uniforms: any MTLBuffer { memory.uniforms }

    /// Where `plan`'s textures go in a heap.
    struct Layout {
        /// `DisplayPlan.textures`, the node passes' scratch textures in pass order, then the kept `OUTPUT` if the plan
        /// writes it.
        let descriptors: [MTLTextureDescriptor]
        let offsets: [Int]
        /// `DisplayStep.Node.index` of each scratch texture's node.
        let scratchNodes: [Int]
        let heapBytes: Int
        let textureBytes: Int

        init(_ plan: DisplayPlan, device: any MTLDevice) throws(MetalError) {
            var textures = plan.textures.map { ($0.size, MTLPixelFormat($0.pixelFormat)) }
            var lifetimes: [ClosedRange<Int>] = []
            for texture in plan.textures {
                guard let lifetime = plan.lifetime(of: texture.name) else { throw .unsupportedPlan("no pass writes \(texture.name)") }
                lifetimes.append(lifetime)
            }
            var scratchNodes: [Int] = []
            for (index, pass) in plan.passes.enumerated() {
                guard case .node(let pass) = pass else { continue }
                for texture in pass.scratch {
                    textures.append((texture.size, MTLPixelFormat(texture.format)))
                    lifetimes.append(index...index)
                    scratchNodes.append(pass.node.index)
                }
            }
            if plan.writesOutput {
                // Later frames' redraws read it, so it lives through every pass.
                textures.append((plan.output.size, MTLPixelFormat(plan.keptOutputFormat)))
                lifetimes.append(0...(plan.passes.count - 1))
            }
            descriptors = textures.map { size, format in
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: format,
                    width: size.width,
                    height: size.height,
                    mipmapped: false
                )
                descriptor.usage = [.shaderRead, .shaderWrite]
                descriptor.storageMode = .private
                descriptor.hazardTrackingMode = .untracked
                return descriptor
            }
            let sizes = descriptors.map { device.heapTextureSizeAndAlign(descriptor: $0) }
            offsets = DisplayResources.placements(sizes: sizes.map { ($0.size, $0.align) }, lifetimes: lifetimes)
            self.scratchNodes = scratchNodes
            heapBytes = zip(offsets, sizes).map { $0 + $1.size }.max() ?? 0
            textureBytes = sizes.reduce(0) { $0 + $1.size }
        }
    }

    init(_ plan: DisplayPlan, layout: Layout, memory: PassMemory, nodes: [RunnableNode], states: [(any NodeState)?]) throws(MetalError) {
        let tableCount = plan.textures.count
        var textures: [any MTLTexture] = []
        for (index, descriptor) in layout.descriptors.enumerated() {
            guard let texture = memory.heap.makeTexture(descriptor: descriptor, offset: layout.offsets[index]) else {
                throw .commandQueueCreation
            }
            texture.label = if index < tableCount {
                plan.textures[index].name.rawValue
            } else if index - tableCount < layout.scratchNodes.count {
                "\(nodes[layout.scratchNodes[index - tableCount]].node.id) scratch"
            } else {
                DisplayTextureName.output.rawValue
            }
            textures.append(texture)
        }
        keptOutput = plan.writesOutput ? textures.removeLast() : nil
        var scratch = [[any MTLTexture]](repeating: [], count: nodes.count)
        for (offset, node) in layout.scratchNodes.enumerated() {
            scratch[node].append(textures[tableCount + offset])
        }
        self.textures = Array(textures[..<tableCount])
        self.scratch = scratch
        self.memory = memory
        self.nodes = nodes
        self.states = states
        nodeResidencySets = nodes.compactMap(\.residencySet)
        heapBytes = layout.heapBytes
        textureBytes = layout.textureBytes
    }

    /// Byte offset of uniform region `pass` in the frame whose slot region starts at `slotOffset`. Pass-major, so a
    /// slot's regions stay where they are whatever the pipeline's pass count, and pipelines can share the buffer.
    func uniformOffset(slotOffset: Int, pass: Int) -> Int {
        (pass * memory.framesInFlight + slotOffset / DisplayEncoder.uniformStride) * DisplayEncoder.uniformStride
    }

    /// Lowest aligned offset for each texture, in order, clear of every earlier one alive in a common pass.
    static func placements(sizes: [(size: Int, align: Int)], lifetimes: [ClosedRange<Int>]) -> [Int] {
        var offsets: [Int] = []
        for (index, texture) in sizes.enumerated() {
            var offset = 0
            var moved = true
            while moved {
                moved = false
                for other in offsets.indices where lifetimes[other].overlaps(lifetimes[index]) {
                    let end = offsets[other] + sizes[other].size
                    if offsets[other] < offset + texture.size, offset < end {
                        offset = (end + texture.align - 1) / texture.align * texture.align
                        moved = true
                    }
                }
            }
            offsets.append(offset)
        }
        return offsets
    }
}
