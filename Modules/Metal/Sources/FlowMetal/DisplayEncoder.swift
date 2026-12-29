import FlowMedia
import FlowModuleAPI
import FlowShaderABI
import Metal

/// Encodes a compiled `DisplayPlan` into a command buffer (docs/architecture/rendering.md#displayruntime): the pipeline
/// states of its passes, their uniforms, the argument table bindings, one dispatch per kernel pass over its output, and
/// the nodes' passes between them.
///
/// `Metal4DisplayPipeline` and `Metal4ImageRenderer` both encode through it, so what passes need (per-pass variants,
/// uniform regions, textures) is written once. Every plan encodes the same way; a one-pass plan is one kernel pass with
/// no `resources` and no barrier, its uniforms in the caller's region. Of the frames it encoded, remembers only which
/// one the kept `OUTPUT` holds; the caller owns the command buffer and `Bindings`, makes `resources.memory` resident,
/// and keeps what the GPU reads alive until the frame completes, `resources` included.
struct DisplayEncoder {
    /// Bytes of one pass's uniforms: `DisplayUniforms` (176), then `OverlayUniforms` (80) at `overlayUniformOffset`,
    /// which keeps their 16-byte alignment; 256 satisfies every buffer-offset alignment.
    static let uniformStride = 256
    static let overlayUniformOffset = 176

    /// Where one frame's constants and bindings go.
    struct Bindings {
        /// From `makeArgumentTable(device:)`.
        let table: any MTL4ArgumentTable
        /// Shared storage with `uniformStride` bytes from `offset`, which is a multiple of it: the frame's slot.
        let uniforms: any MTLBuffer
        let offset: Int
    }

    /// An overlay drawn this frame.
    struct Overlay {
        let texture: any MTLTexture
        let frame: OverlayFrame
    }

    /// Identifies a frame without retaining its buffer; pools reuse buffers, but not with the same time.
    struct FrameKey: Equatable {
        let buffer: ObjectIdentifier
        let pts: MediaTime
        let generation: UInt32

        init(_ frame: VideoFrame) {
            buffer = ObjectIdentifier(frame.pixelBuffer)
            pts = frame.pts
            generation = frame.generation
        }
    }

    /// What `encode` encoded.
    struct Encoded {
        /// Passes (docs/benchmark.md#pass-count).
        let passes: Int
        /// Only `DisplayPlan.redrawPasses`: a new overlay on the frame the kept `OUTPUT` holds.
        let redraw: Bool
        /// Wrote a timestamp before the first pass and after each into the heap given; never for a redraw.
        let timed: Bool
    }

    /// A pipeline state and the threadgroup it dispatches with.
    private struct Kernel {
        let state: any MTLComputePipelineState
        let threadgroup: MTLSize

        /// One SIMD group wide, half the maximum tall: neighbors share source texels in the texture cache.
        /// On M4 Max 32 × 16 upscales about 25% faster than 32 × 8; 1:1 is bandwidth bound either way.
        init(_ state: any MTLComputePipelineState) {
            self.state = state
            let width = state.threadExecutionWidth
            threadgroup = MTLSize(width: width, height: max(state.maxTotalThreadsPerThreadgroup / width / 2, 1), depth: 1)
        }
    }

    /// What a pass reads or writes.
    enum Texture: Equatable {
        /// Every decoded plane of the frame.
        case source
        /// One decoded plane of the frame.
        case decoded(Int)
        case target
        /// The kept `OUTPUT`.
        case kept
        /// Into `DisplayResources.textures`.
        case table(Int)
    }

    /// What a kernel pass binds past `FLOW_TEXTURE_PLANE0`: chroma, if the pass reads planes and chroma is not in the
    /// source's planes it binds.
    private enum Chroma: Equatable {
        /// The decoded chroma planes.
        case decoded
        /// Cb and Cr in one texture.
        case texture(Texture)
    }

    // A class so each frame borrows its `DisplayProgram` rather than copying it out of `passes`.
    private final class KernelPass {
        let program: DisplayProgram
        let kernel: Kernel
        let overlayKernel: Kernel?
        let input: Texture
        let chroma: Chroma?
        /// With textures in place of the planes.
        let planeAlignment: PlaneAlignment?
        let output: Texture
        /// Its uniform region in each frame (`uniformRegion`); `sampler`'s is the next.
        let uniforms: Int
        /// The sampler node that fetches its input, and its state for the plan.
        let sampler: (any Metal4SamplerNode)?
        let samplerState: (any NodeState)?

        init(
            program: DisplayProgram,
            kernel: Kernel,
            overlayKernel: Kernel?,
            input: Texture,
            chroma: Chroma?,
            planeAlignment: PlaneAlignment?,
            output: Texture,
            uniforms: Int,
            sampler: (any Metal4SamplerNode)?,
            samplerState: (any NodeState)?
        ) {
            self.program = program
            self.kernel = kernel
            self.overlayKernel = overlayKernel
            self.input = input
            self.chroma = chroma
            self.planeAlignment = planeAlignment
            self.output = output
            self.uniforms = uniforms
            self.sampler = sampler
            self.samplerState = samplerState
        }
    }

    private struct ShaderNodePass {
        let node: any Metal4ShaderNode
        /// `Metal4NodePass.state`.
        let state: (any NodeState)?
        let input: Texture
        /// `DisplayTexture.transform` of the input.
        let inputTransform: TextureTransform
        /// `Metal4NodePass.inputMultiplier`.
        let inputMultiplier: Float
        let bindings: [Metal4NodeBindings.Entry]
        /// `DisplayStep.Node.index`, which keys `DisplayResources.scratch`.
        let index: Int
        let output: Texture
        /// Its uniform region in each frame (`uniformRegion`).
        let uniforms: Int
    }

    private enum Pass {
        case kernel(KernelPass)
        case node(ShaderNodePass)
    }

    /// The first kernel pass, which reads decoded planes.
    // Not its program: a copy would put another 416 bytes in every encoder and every copy of one.
    private let first: KernelPass
    /// The first kernel pass's, which reads decoded planes.
    var program: DisplayProgram { first.program }
    /// Every pass of the plan: nodes and merges at the plane hooks, then a kernel pass converting the source.
    private let passes: [Pass]
    /// `DisplayPlan.redrawPasses`.
    private let redrawPasses: [Pass]
    /// Before which of `passes` and `redrawPasses` a barrier waits for the passes before (`barriers(_:)`).
    let barriers: [Bool]
    let redrawBarriers: [Bool]
    /// The plan's textures, kept `OUTPUT`, and uniform regions, in `pool`'s memory; `nil` for one pass, whose uniforms
    /// fit the caller's region.
    let resources: DisplayResources?
    /// `NodeTextures.state` of the plan's nodes; each frame holds them (`FrameSlot.states`) until the GPU finishes, as a
    /// sampler's may own memory its uniforms point at.
    let states: [(any NodeState)?]
    /// Passes encoded per frame, and per redraw (docs/benchmark.md#pass-count).
    let passCount: Int
    let redrawPassCount: Int
    /// Whether `encode` blends an overlay it is given.
    let blendsOverlays: Bool
    /// The frame whose picture the kept `OUTPUT` holds (`DisplayPlan.writesOutput`).
    private var keptFrame: FrameKey?
    /// What nodes read each frame.
    private var frameInfo: NodeFrameInfo

    /// Off the Render thread; `pool`'s caller's thread. Pipeline states come from `context`'s cache, compiled now on
    /// first use unless prepared (`kernels(of:nodes:)`, docs/architecture/rendering.md#displayruntime). `nodes`: what
    /// `DisplayStep.Node.index` points into, each prepared on `context`'s device, and `states` their
    /// `NodeTextures.state` (empty for none); `pool`: the memory a multi-pass plan draws with, shared with the caller's
    /// other encoders.
    init(_ plan: DisplayPlan, context: Metal4Context, nodes: [any ShaderNode] = [], states: [(any NodeState)?] = [], pool: PassMemoryPool) throws(MetalError) {
        // The plan invariants (docs/architecture/rendering.md#plan-invariants) hold; only what this runtime cannot run throws.
        precondition(plan.passes.last?.output == .target, "The last pass writes the target")
        precondition(plan.passes.count > 1 || !plan.writesOutput, "Only a plan of more than one pass writes OUTPUT")
        // Every presenter of this runtime must be able to show the output.
        _ = try LayerFormat(plan.output.color)
        var builder = try PassBuilder(plan: plan, context: context, nodes: nodes, states: states)
        var passes: [Pass] = []
        for (pass, writesOutput) in Self.passes(of: plan) {
            try passes.append(builder.make(pass, writesOutput: writesOutput))
        }
        let kernels = passes.lazy.compactMap { pass in
            if case .kernel(let kernel) = pass { kernel } else { nil }
        }
        guard let reading = kernels.first else { preconditionFailure("A fused pass converts the source") }
        var redrawPasses: [Pass] = []
        for (pass, writesOutput) in Self.redrawPasses(of: plan) {
            try redrawPasses.append(builder.make(pass, writesOutput: writesOutput))
        }
        first = reading
        self.passes = passes
        self.redrawPasses = redrawPasses
        passCount = passes.count
        redrawPassCount = redrawPasses.count
        blendsOverlays = passes.contains { pass in
            if case .kernel(let kernel) = pass { kernel.overlayKernel != nil } else { false }
        }
        let resources = try pool.resources(for: plan, uniformRegions: builder.uniformRegions, nodes: builder.nodes)
        func placeBarriers(_ passes: [(pass: DisplayPass, writesOutput: Bool)]) -> [Bool] {
            guard let resources else { return passes.map { _ in false } }
            return Self.barriers(passes.map { Self.access(of: $0.pass, writesOutput: $0.writesOutput, in: plan, resources: resources) })
        }
        barriers = placeBarriers(Self.passes(of: plan))
        redrawBarriers = placeBarriers(Self.redrawPasses(of: plan))
        self.resources = resources
        self.states = states
        frameInfo = NodeFrameInfo(plan)
    }

    /// Whether a frame whose picture is already in the kept `OUTPUT` can run only `redrawPasses`.
    private var reusesOutput: Bool { !redrawPasses.isEmpty }

    /// An argument table with room for every binding `encode` makes.
    static func makeArgumentTable(device: any MTLDevice) throws(MetalError) -> any MTL4ArgumentTable {
        let descriptor = MTL4ArgumentTableDescriptor()
        descriptor.maxBufferBindCount = Int(FLOW_BUFFER_SAMPLER) + 1
        descriptor.maxTextureBindCount = Int(FLOW_TEXTURE_OUTPUT) + 1
        do {
            return try device.makeArgumentTable(descriptor: descriptor)
        } catch {
            throw .commandQueueCreation
        }
    }

    /// Encodes `source` drawn into `target` on a display at `headroom` (`VSyncTiming.headroom`), with `overlay` blended
    /// if `blendsOverlays`, into `commandBuffer`, which the caller has begun, ends, and commits; `nil` if Metal made no
    /// encoder. `frame` identifies a frame of a sequence: a new overlay on the one the kept `OUTPUT` holds runs only
    /// `DisplayPlan.redrawPasses` (ADR 25). `target` is of the plan's output (`Metal4DisplayPipeline.render`).
    /// `timestamps`: a heap of `passCount + 1` entries to time each pass in (`DisplayPassTimer`), unless redrawing.
    mutating func encode(
        _ source: SourceTextures,
        frame: FrameKey? = nil,
        overlay: Overlay?,
        into target: any MTLTexture,
        headroom: Double = 1,
        commandBuffer: any MTL4CommandBuffer,
        bindings: Bindings,
        timestamps: (any MTL4CounterHeap)? = nil
    ) -> Encoded? {
        let redraw = reusesOutput && frame != nil && keptFrame == frame
        let drawn = Frame(source: source, overlay: overlay, target: target, headroom: headroom, info: frameInfo.next())
        let timestamps = redraw ? nil : timestamps
        guard encode(redraw: redraw, drawn, commandBuffer: commandBuffer, bindings: bindings, timestamps: timestamps) else {
            return nil
        }
        if reusesOutput, !redraw, let frame { keptFrame = frame }
        return Encoded(passes: redraw ? redrawPassCount : passCount, redraw: redraw, timed: timestamps != nil)
    }

    /// What one frame draws.
    private struct Frame {
        let source: SourceTextures
        let overlay: Overlay?
        let target: any MTLTexture
        let headroom: Double
        let info: FlowFrameInfo
    }

    /// Where a pass's uniforms go this frame.
    private struct UniformRegion {
        let contents: UnsafeMutableRawPointer
        let address: UInt64
    }

    /// `passes`, or with `redraw` `redrawPasses`, in order in one compute encoder, with a barrier before each that
    /// `barriers` marks; with `timestamps`, before each but the first, and a timestamp before the first pass and one
    /// after each.
    private func encode(
        redraw: Bool,
        _ frame: Frame,
        commandBuffer: any MTL4CommandBuffer,
        bindings: Bindings,
        timestamps: (any MTL4CounterHeap)?
    ) -> Bool {
        let (passes, barriers) = redraw ? (redrawPasses, redrawBarriers) : (self.passes, barriers)
        if let resources {
            for set in resources.nodeResidencySets {
                commandBuffer.useResidencySet(set)
            }
        }
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { return false }
        if resources != nil {
            // Frames share the textures and the kept OUTPUT, pipelines the heap under textures of other formats and
            // places, and the queue may overlap command buffers: wait for the frame before.
            encoder.barrier(afterQueueStages: .dispatch, beforeStages: .dispatch, visibilityOptions: [.device, .resourceAlias])
        }
        // Precise: relaxed ones may only mark the encoder's bounds.
        if let timestamps { encoder.writeTimestamp(granularity: .precise, counterHeap: timestamps, index: 0) }
        for index in passes.indices {
            // Timed, each pass waits for the one before, so its time is its own.
            if barriers[index] || (timestamps != nil && index > 0) {
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: [.device, .resourceAlias])
            }
            switch passes[index] {
            case .kernel(let pass):
                encode(pass, frame, encoder: encoder, bindings: bindings)
            case .node(let pass):
                encode(pass, frame, encoder: encoder, bindings: bindings)
            }
            if let timestamps { encoder.writeTimestamp(granularity: .precise, counterHeap: timestamps, index: index + 1) }
        }
        encoder.endEncoding()
        return true
    }

    private func encode(_ pass: KernelPass, _ frame: Frame, encoder: any MTL4ComputeCommandEncoder, bindings: Bindings) {
        guard let output = texture(pass.output, frame) else { return }
        let program = pass.program
        let table = bindings.table
        let outputSize = PixelSize(width: output.width, height: output.height)
        let region = uniformRegion(pass.uniforms, bindings: bindings)
        let input = texture(pass.input, frame)
        // Chroma maps from the decoded planes' sizes whatever textures take their place.
        var uniforms = if program.input == .rgb {
            program.uniforms(luma: outputSize, chroma: outputSize, headroom: frame.headroom)
        } else {
            program.uniforms(frame.source, headroom: frame.headroom)
        }
        if pass.sampler != nil, let input {
            uniforms.sample = DisplayProgram.sampleUniform(uniforms, samplerInput: PixelSize(width: input.width, height: input.height))
        }
        if let alignment = pass.planeAlignment { uniforms.chroma = alignment.chroma(uniforms.chroma) }
        region.contents.storeBytes(of: uniforms, as: DisplayUniforms.self)
        table.setAddress(region.address, index: Int(FLOW_BUFFER_UNIFORMS))
        if pass.input == .source {
            table.setSource(frame.source)
        } else if let input {
            table.setTexture(input.gpuResourceID, index: Int(FLOW_TEXTURE_PLANE0))
        }
        if let chroma = pass.chroma { bind(chroma, frame, table: table) }
        table.setTexture(output.gpuResourceID, index: Int(FLOW_TEXTURE_TARGET))
        if let sampler = pass.sampler {
            let samplerRegion = uniformRegion(pass.uniforms + 1, bindings: bindings)
            sampler.encode(uniforms: samplerRegion.contents, headroom: frame.headroom, state: pass.samplerState)
            table.setAddress(samplerRegion.address, index: Int(FLOW_BUFFER_SAMPLER))
        }
        if program.writesOutput, let kept = resources?.keptOutput {
            table.setTexture(kept.gpuResourceID, index: Int(FLOW_TEXTURE_OUTPUT))
        }
        var kernel = pass.kernel
        if let overlay = frame.overlay, let overlayKernel = pass.overlayKernel {
            region.contents.storeBytes(
                of: program.overlayUniforms(overlay.frame, target: outputSize),
                toByteOffset: Self.overlayUniformOffset,
                as: OverlayUniforms.self
            )
            table.setAddress(region.address + UInt64(Self.overlayUniformOffset), index: Int(FLOW_BUFFER_OVERLAY))
            table.setTexture(overlay.texture.gpuResourceID, index: Int(FLOW_TEXTURE_OVERLAY))
            kernel = overlayKernel
        }
        encoder.setComputePipelineState(kernel.state)
        encoder.setArgumentTable(table)
        encoder.dispatchThreads(
            threadsPerGrid: MTLSize(width: output.width, height: output.height, depth: 1),
            threadsPerThreadgroup: kernel.threadgroup
        )
    }

    private func encode(_ pass: ShaderNodePass, _ frame: Frame, encoder: any MTL4ComputeCommandEncoder, bindings: Bindings) {
        guard let input = texture(pass.input, frame), let output = texture(pass.output, frame) else {
            return
        }
        let region = uniformRegion(pass.uniforms, bindings: bindings)
        pass.node.encode(encoder, pass: Metal4NodePass(
            input: input,
            inputTransform: pass.inputTransform,
            output: output,
            uniforms: region.contents,
            uniformAddress: region.address,
            headroom: frame.headroom,
            inputMultiplier: pass.inputMultiplier,
            bindings: Metal4NodeBindings(pass.bindings, source: frame.source, resources: resources),
            scratch: resources?.scratch[pass.index] ?? [],
            state: pass.state,
            frameInfo: frame.info
        ))
    }
}

extension DisplayEncoder {
    /// Binds `chroma` after `FLOW_TEXTURE_PLANE0`.
    private func bind(_ chroma: Chroma, _ frame: Frame, table: any MTL4ArgumentTable) {
        switch chroma {
        case .decoded:
            for plane in 1..<frame.source.count {
                table.setTexture(frame.source[plane].gpuResourceID, index: Int(FLOW_TEXTURE_PLANE0) + plane)
            }
        case .texture(let name):
            if let texture = texture(name, frame) { table.setTexture(texture.gpuResourceID, index: Int(FLOW_TEXTURE_PLANE1)) }
        }
    }

    /// Uniform region `index` of this frame: the pass's own in `resources`, or without them the caller's slot region,
    /// which holds the one pass's.
    private func uniformRegion(_ index: Int, bindings: Bindings) -> UniformRegion {
        guard let resources else {
            let buffer = bindings.uniforms
            return UniformRegion(contents: buffer.contents() + bindings.offset, address: buffer.gpuAddress + UInt64(bindings.offset))
        }
        let (buffer, offset) = (resources.uniforms, resources.uniformOffset(slotOffset: bindings.offset, pass: index))
        return UniformRegion(contents: buffer.contents() + offset, address: buffer.gpuAddress + UInt64(offset))
    }

    private func texture(_ texture: Texture, _ frame: Frame) -> (any MTLTexture)? {
        switch texture {
        case .source: nil
        case .decoded(let plane): frame.source[plane]
        case .target: frame.target
        case .kept: resources?.keptOutput
        case .table(let index): resources?.textures[index]
        }
    }
}

extension DisplayEncoder {
    /// Makes a plan's passes, each kernel or node pass with a uniform region of its own.
    private struct PassBuilder {
        let plan: DisplayPlan
        let context: Metal4Context
        /// What `DisplayStep.Node.index` points into, prepared.
        let nodes: [RunnableNode]
        /// Their `NodeTextures.state`.
        let states: [(any NodeState)?]
        private(set) var uniformRegions = 0

        init(plan: DisplayPlan, context: Metal4Context, nodes: [any ShaderNode], states: [(any NodeState)?]) throws(MetalError) {
            self.plan = plan
            self.context = context
            self.nodes = try DisplayEncoder.runnable(nodes, context: context)
            self.states = states.isEmpty ? nodes.map { _ in nil } : states
        }

        mutating func make(_ pass: DisplayPass, writesOutput: Bool) throws(MetalError) -> Pass {
            uniformRegions += 1
            switch pass {
            case .node(let pass): return .node(node(pass))
            case .fused(let pass): return try .kernel(kernel(pass, writesOutput: writesOutput))
            }
        }

        private func node(_ pass: NodePass) -> ShaderNodePass {
            let index = pass.node.index
            guard nodes.indices.contains(index), case .shader(let node) = nodes[index] else {
                preconditionFailure("Node pass \(index) is a shader node of `nodes`")
            }
            let decodedMultiplier = DisplayProgram.decodedMultiplier(plan.source.pixelFormat)
            func multiplier(_ name: DisplayTextureName) -> Float {
                name.decodedPlane == nil ? 1 : decodedMultiplier
            }
            return ShaderNodePass(
                node: node,
                state: states[index],
                input: DisplayEncoder.texture(pass.input, in: plan),
                inputTransform: DisplayEncoder.transform(of: pass.input, in: plan),
                inputMultiplier: multiplier(pass.input),
                bindings: pass.bindings.map { name in
                    let source: Metal4NodeBindings.Source = switch DisplayEncoder.texture(name, in: plan) {
                    case .decoded(let plane): .decoded(plane)
                    case .table(let index): .table(index)
                    default: preconditionFailure("Node binding \(name) is a decoded plane or in the texture table")
                    }
                    return .init(source: source, transform: DisplayEncoder.transform(of: name, in: plan), multiplier: multiplier(name))
                },
                index: index,
                output: DisplayEncoder.texture(pass.output, in: plan),
                uniforms: uniformRegions - 1
            )
        }

        private mutating func kernel(_ pass: FusedPass, writesOutput: Bool) throws(MetalError) -> KernelPass {
            let kernels = PassKernel(plan, pass: pass, writesOutput: writesOutput, nodes: nodes.map(\.node))
            let uniforms = uniformRegions - 1
            let function = kernels.program.sampler.flatMap { nodes[$0].function }
            if kernels.sampler != nil { uniformRegions += 1 }
            let (input, chroma) = DisplayEncoder.inputs(of: pass.fetch, in: plan)
            let context = context
            func compile(_ variant: KernelVariant) throws(MetalError) -> Kernel {
                try Kernel(context.pipelineState(for: variant, sampler: function))
            }
            return try KernelPass(
                program: kernels.program,
                kernel: compile(kernels.variant),
                overlayKernel: kernels.overlayVariant.map(compile),
                input: input,
                chroma: chroma,
                planeAlignment: PlaneAlignment(pass.fetch, in: plan),
                output: DisplayEncoder.texture(pass.output, in: plan),
                uniforms: uniforms,
                sampler: kernels.sampler,
                samplerState: kernels.program.sampler.flatMap { states[$0] }
            )
        }
    }

    /// Where `name`'s samples sit: its `DisplayTexture.transform`, or for a decoded chroma plane, which the plan does not
    /// list, the source's chroma location, as `FlowGraph` gives nodes.
    static func transform(of name: DisplayTextureName, in plan: DisplayPlan) -> TextureTransform {
        if let texture = plan.texture(name) { return texture.transform }
        let format = plan.source.pixelFormat
        guard let plane = name.decodedPlane, format.planeLayout.isChroma(plane: plane), let subsampling = format.chromaSubsampling else {
            return .identity
        }
        return DisplayStep.ChromaUpsample(subsampling: subsampling, location: plan.source.color.chromaLocation)
            .transform(chromaSize: subsampling.chromaSize(for: plan.source.size))
    }

    /// What `fetch` binds at `FLOW_TEXTURE_PLANE0`, and the chroma it binds after it.
    private static func inputs(of fetch: FusedPass.Fetch, in plan: DisplayPlan) -> (Texture, Chroma?) {
        let planes: FusedPass.SourcePlanes
        switch fetch {
        case .source: return (.source, nil)
        case .sourceTextures(_, let sourcePlanes): planes = sourcePlanes
        case .planes(let merge): planes = merge.planes
        case .texture(let name), .sampler(_, let name): return (texture(name, in: plan), nil)
        }
        switch planes {
        case .native(let name): return (texture(name, in: plan), nil)
        case .separate(let luma, let chroma):
            // Without chroma (luma alone), the kernel binds no chroma.
            let decodedChroma: Chroma? = plan.source.pixelFormat.planeLayout == .luma ? nil : .decoded
            return (texture(luma, in: plan), chroma.map { .texture(texture($0, in: plan)) } ?? decodedChroma)
        }
    }

    /// A texture of `plan`, the kept `OUTPUT`, or a decoded plane.
    static func texture(_ name: DisplayTextureName, in plan: DisplayPlan) -> Texture {
        if name == .output { return .kept }
        if let plane = name.decodedPlane { return .decoded(plane) }
        guard let index = plan.textures.firstIndex(where: { $0.name == name }) else {
            preconditionFailure("Texture \(name) is in the texture table")
        }
        return .table(index)
    }

    static func texture(_ output: PassOutput, in plan: DisplayPlan) -> Texture {
        switch output {
        case .target: .target
        case .texture(let name): texture(name, in: plan)
        }
    }

    /// `nodes` as this runtime's; throws for any that is not, before anything is prepared.
    static func metalNodes(_ nodes: [any ShaderNode]) throws(MetalError) -> [Metal4Node] {
        var metal: [Metal4Node] = []
        for node in nodes {
            let isSampler = node.descriptor.isSampler
            let shader = isSampler ? nil : node as? any Metal4ShaderNode
            let sampler = isSampler ? node as? any Metal4SamplerNode : nil
            guard node.runtime == Metal4DisplayRuntime.runtimeID, shader != nil || sampler != nil else {
                let kind = isSampler ? "Metal4SamplerNode" : "Metal4ShaderNode"
                throw .unsupportedPlan("node \(node.descriptor.id) is not an \(kind)")
            }
            if let shader { metal.append(.shader(shader)) } else if let sampler { metal.append(.sampler(sampler)) }
        }
        return metal
    }

    /// Any thread but Render. `nodes` as this runtime's, prepared on `context`'s device, which remembers them.
    static func runnable(_ nodes: [any ShaderNode], context: Metal4Context) throws(MetalError) -> [RunnableNode] {
        var runnable: [RunnableNode] = []
        for node in try metalNodes(nodes) {
            do {
                switch node {
                case .shader(let shader):
                    try shader.prepare(device: context.device)
                    runnable.append(.shader(shader))
                    context.didPrepare(shader)
                case .sampler(let sampler):
                    try runnable.append(.sampler(sampler, sampler.prepare(device: context.device)))
                    context.didPrepare(sampler)
                }
            } catch {
                throw .pipelineCreation("node \(node.id): \(error)")
            }
        }
        return runnable
    }
}

extension DisplayProgram {
    /// Uniforms for `source` drawn on a display at `headroom`.
    func uniforms(_ source: SourceTextures, headroom: Double = 1) -> DisplayUniforms {
        uniforms(luma: source.size(ofPlane: 0), chroma: source.size(ofPlane: chromaPlane), headroom: headroom)
    }
}

extension MTL4ArgumentTable {
    /// Binds every plane of `source` (`FLOW_TEXTURE_PLANE0 + i`).
    func setSource(_ source: SourceTextures) {
        for plane in 0..<source.count {
            setTexture(source[plane].gpuResourceID, index: Int(FLOW_TEXTURE_PLANE0) + plane)
        }
    }
}

extension MTLPixelFormat {
    init(_ format: DisplayPixelFormat) {
        self = switch format {
        case .bgra8Unorm: .bgra8Unorm
        case .rgb10a2Unorm: .rgb10a2Unorm
        case .bgr10a2Unorm: .bgr10a2Unorm
        case .rgba16Float: .rgba16Float
        }
    }

    init(_ format: TextureFormat) {
        self = switch format {
        case .r16Float: .r16Float
        case .rg16Float: .rg16Float
        case .rgba16Float: .rgba16Float
        case .r32Float: .r32Float
        case .rg32Float: .rg32Float
        case .rgba32Float: .rgba32Float
        }
    }
}
