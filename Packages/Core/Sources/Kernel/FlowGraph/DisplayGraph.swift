import Darwin
public import FlowMedia
public import FlowModuleAPI
import FlowPlayerAPI

/// Everything the Display Graph depends on; recompile when any field but `source.frameRate` changes.
public struct DisplayGraphInput: Sendable, Equatable {
    /// The decoded frames.
    public var source: StreamSpec
    /// The user's properties.
    public var options: RenderOptions
    public var outputSize: PixelSize
    /// `DisplayTarget.headroom`.
    public var headroom: Double
    /// `DisplayTarget.capability`, or `OutputCapability.sdr` for an image.
    public var capability: OutputCapability
    /// Overlays are composited: an `OverlayQueue` is attached (docs/architecture/rendering.md#built-in-steps).
    public var overlay: Bool

    public init(
        source: StreamSpec,
        options: RenderOptions = RenderOptions(),
        outputSize: PixelSize,
        headroom: Double = 1,
        capability: OutputCapability = .compositor,
        overlay: Bool = false
    ) {
        self.source = source
        self.options = options
        self.outputSize = outputSize
        self.headroom = headroom
        self.capability = capability
        self.overlay = overlay
    }

    /// Frames of `source` drawn into `target`.
    public init(source: StreamSpec, options: RenderOptions, target: DisplayTarget, overlay: Bool = false) {
        self.init(
            source: source,
            options: options,
            outputSize: target.size,
            headroom: target.headroom,
            capability: target.capability,
            overlay: overlay
        )
    }
}

/// Deterministic cost of a `DisplayPlan` (docs/benchmark.md#pass-count); kept out of the plan, which runtimes see.
public struct DisplayCost: Sendable, Hashable {
    public var passCount: Int
    /// Peak bytes of `DisplayPlan.textures` and scratch textures alive at once (docs/architecture/rendering.md#texture-table).
    public var textureBytesPeak: Int
    /// Texture bytes read per frame, counted for each pass that reads them.
    public var bytesReadPerFrame: Int
    /// Texture bytes written per frame.
    public var bytesWrittenPerFrame: Int

    public init(passCount: Int, textureBytesPeak: Int, bytesReadPerFrame: Int, bytesWrittenPerFrame: Int) {
        self.passCount = passCount
        self.textureBytesPeak = textureBytesPeak
        self.bytesReadPerFrame = bytesReadPerFrame
        self.bytesWrittenPerFrame = bytesWrittenPerFrame
    }
}

public enum DisplayGraphError: Error, Sendable, Hashable, CustomStringConvertible {
    case emptySource
    case emptyOutput
    /// The output capability has no color space or format for the source.
    case unsupportedOutput
    /// The plan needs a step the runtime lacks (`SupportedSteps`): a required one, or one of the graph's tone mapping
    /// where the compositor cannot tone map.
    case unsupportedStep(DisplayStep.Kind)

    public var description: String {
        switch self {
        case .emptySource: "empty source"
        case .emptyOutput: "empty output"
        case .unsupportedOutput: "no output color or format for the source"
        case .unsupportedStep(let kind): "the display runtime has no \(kind) step"
        }
    }
}

/// Compiles the Display Graph into a `DisplayPlan` (docs/architecture/rendering.md#display-graph).
///
/// Built-in steps (bilinear chroma upsampling, YUV→RGB, hardware-bilinear `scale` with rotation and letterbox,
/// overlay blending when overlays are attached) fuse into one pass; modules' nodes run at their hooks, each in a pass
/// of its own, or a sampler as the fetch of a pass the steps after it join (docs/architecture/rendering.md#hook-points).
public enum DisplayGraph {
    /// What `compile` returns: the plan for the runtime, and its cost for statistics and tests.
    public struct Compiled: Sendable {
        public var plan: DisplayPlan
        public var cost: DisplayCost
        /// Cost of `plan.redrawPasses`; `nil` without them.
        public var redrawCost: DisplayCost?
        /// For `DisplayConnection.makePipeline(_:nodes:states:)`: what `DisplayStep.Node.index` points into.
        public var nodes: [any ShaderNode] = []
        /// Each of `nodes`' `NodeTextures.state` for this plan, at the same index.
        public var states: [(any NodeState)?] = []
        /// Offered nodes the plan leaves out, for logs.
        public var skipped: [SkippedNode] = []
        /// What tone maps HDR, for statistics: `system` (the compositor), `bt2390` (the runtime's fallback), or a node
        /// id; `nil` for SDR.
        public var toneMapper: String?
    }

    /// Intermediate texture format between passes; holds YUV or RGB at shader precision.
    static let intermediateFormat = TextureFormat.rgba16Float
    /// The same for chroma alone, merged from the frame's planes.
    static let chromaFormat = TextureFormat.rg16Float

    /// `nodes`: modules' nodes for the runtime that will run the plan; without them the plan has built-in steps only.
    /// `supportedSteps`: that runtime's, which the plan stays within (docs/architecture/rendering.md#runtime-interface).
    // swiftlint:disable:next function_body_length - Stages stay inline: one apart that took `input` copied it, +2.7% Micro `DisplayGraph.compile` instructions.
    public static func compile(
        _ input: DisplayGraphInput,
        nodes: DisplayNodes? = nil,
        supportedSteps: SupportedSteps = .all
    ) throws(DisplayGraphError) -> Compiled {
        guard !input.source.size.isEmpty else { throw .emptySource }
        guard !input.outputSize.isEmpty else { throw .emptyOutput }

        let color = input.source.color.resolved(for: input.source.size)
        let options = input.options
        let geometry = input.source.geometry.rotated(by: options.rotation)
        let displaySize = geometry.displaySize(for: input.source.size)
        let destination = letterbox(displaySize, in: input.outputSize)
        // Omitted at neutral, so the plan and kernel stay those of an unadjusted picture. A runtime without `colorAdjust`
        // gets that plan, and without `overlay` that of no subtitle renderer (docs/architecture/rendering.md#runtime-interface).
        let adjustment = options.adjustment == .neutral || !supportedSteps.contains(.colorAdjust) ? nil : options.adjustment.operation(transfer: color.transfer)
        let overlay = input.overlay && supportedSteps.contains(.overlay)
        let preferred = toneMapRoute(color.transfer, choice: options.toneMapper, headroom: input.headroom, capability: input.capability)
        let (route, missingToneMapStep) = try toneMapRoute(preferred, color.transfer, capability: input.capability, supportedSteps: supportedSteps)
        let drawable = try output(
            for: color,
            bitDepth: input.source.pixelFormat.bitDepth,
            hdr: input.source.hdr,
            adjustment: adjustment,
            headroom: input.headroom,
            capability: input.capability,
            route: route
        )
        // The destination in the stored orientation: what a `scale` node resamples to.
        let scaledSize = geometry.rotation.isQuarterTurn
            ? PixelSize(width: destination.height, height: destination.width)
            : PixelSize(width: destination.width, height: destination.height)
        let toneMap = toneMapOperation(route, transfer: color.transfer, hdr: input.source.hdr, adjustment: adjustment)
        var builder = StepBuilder(
            scheduler: NodeScheduler(
                nodes,
                nativeSize: input.source.size,
                scaledSize: scaledSize,
                outputSize: input.outputSize,
                options: options,
                toneMapPeaks: toneMap.map { ($0.sourcePeak, $0.targetPeak) }
            ),
            spec: NodeSpec(texture: TextureSpec(size: input.source.size, pixelFormat: intermediateFormat))
        )
        if let missingToneMapStep { builder.leaveOut(every: .tonemap, reason: "the runtime has no \(missingToneMapStep)") }
        let toneMapper = steps(
            for: input,
            color: color,
            adjustment: adjustment,
            overlay: overlay,
            toneMap: toneMap,
            drawable: drawable,
            supportedSteps: supportedSteps,
            into: &builder
        )
        builder.finish()
        // Optional steps are left out by now, so this is a required one.
        if let missing = supportedSteps.firstMissing(in: builder.entries) { throw .unsupportedStep(missing) }

        let layout = PassSplitter.split(builder.entries, references: builder.references, cuts: builder.cuts)
        let plan = DisplayPlan(
            source: .init(size: input.source.size, pixelFormat: input.source.pixelFormat, color: color),
            output: .init(size: input.outputSize, pixelFormat: drawable.pixelFormat, color: drawable.color),
            geometry: .init(
                rotation: geometry.rotation,
                mirrored: geometry.mirrored,
                displaySize: displaySize,
                destination: destination
            ),
            passes: layout.passes,
            textures: layout.textures,
            writesOutput: writesOutput(overlay: overlay, passCount: layout.passes.count)
        )
        return Compiled(
            plan: plan,
            cost: cost(of: plan),
            redrawCost: plan.writesOutput ? redrawCost(of: plan) : nil,
            nodes: builder.scheduler.bound,
            states: builder.scheduler.states,
            skipped: builder.scheduler.skipped,
            toneMapper: route == .compositor ? "system" : toneMapper
        )
    }

    /// Deterministic estimates for `plan` (docs/benchmark.md#pass-count); overlays are left out, as their size is known
    /// only per frame.
    public static func cost(of plan: DisplayPlan) -> DisplayCost {
        var read = 0
        var written = plan.output.size.area * plan.output.pixelFormat.bytesPerPixel
        for pass in plan.passes {
            read += bytesRead(by: pass, in: plan)
        }
        for texture in plan.textures {
            written += byteCount(texture)
        }
        if plan.writesOutput {
            written += keptOutputBytes(plan)
        }
        return DisplayCost(
            passCount: plan.passes.count,
            textureBytesPeak: textureBytesPeak(plan),
            bytesReadPerFrame: read,
            bytesWrittenPerFrame: written
        )
    }

    /// Estimates for `plan.redrawPasses`, as `cost(of:)`: the kept output read, and what they write.
    public static func redrawCost(of plan: DisplayPlan) -> DisplayCost {
        let passes = plan.redrawPasses
        var read = 0
        var written = plan.output.size.area * plan.output.pixelFormat.bytesPerPixel
        for pass in passes {
            read += pass.input == .output ? keptOutputBytes(plan) : bytesRead(by: pass, in: plan)
            if case .texture(let name) = pass.output { written += plan.texture(name).map(byteCount) ?? 0 }
        }
        var redraw = plan
        redraw.passes = passes
        redraw.writesOutput = false
        return DisplayCost(
            passCount: passes.count,
            textureBytesPeak: textureBytesPeak(redraw),
            bytesReadPerFrame: read,
            bytesWrittenPerFrame: written
        )
    }

    /// Bytes of the decoded planes and textures `pass` reads.
    static func bytesRead(by pass: DisplayPass, in plan: DisplayPlan) -> Int {
        let source = plan.source
        func plane(_ index: Int) -> Int {
            source.pixelFormat.byteCount(ofPlane: index, for: source.size)
        }
        func texture(_ name: DisplayTextureName) -> Int {
            name.decodedPlane.map(plane) ?? plan.texture(name).map(byteCount) ?? 0
        }
        let planeCount = source.pixelFormat.planeLayout.planeCount
        let planes: FusedPass.SourcePlanes
        switch pass {
        case .node(let pass):
            return pass.bindings.reduce(pass.node.readsInput ? texture(pass.input) : 0) { $0 + texture($1) }
        case .fused(let fused):
            switch fused.fetch {
            case .texture(let name), .sampler(_, let name):
                return texture(name)
            case .source:
                return (0..<planeCount).reduce(0) { $0 + plane($1) }
            case .sourceTextures(_, let sourcePlanes):
                planes = sourcePlanes
            case .planes(let merge):
                // A chroma merge reads only chroma.
                if merge.output == .chroma, case .separate(_, let chroma) = merge.planes {
                    return chroma.map(texture) ?? (1..<planeCount).reduce(0) { $0 + plane($1) }
                }
                planes = merge.planes
            }
        }
        switch planes {
        case .separate(let luma, let chroma?): return texture(luma) + texture(chroma)
        case .separate(let luma, nil): return (1..<planeCount).reduce(texture(luma)) { $0 + plane($1) }
        case .native(let name): return texture(name)
        }
    }

    /// The kept `output` (`DisplayPlan.writesOutput`): output size, `DisplayPlan.keptOutputFormat`.
    static func keptOutputBytes(_ plan: DisplayPlan) -> Int {
        plan.output.size.area * plan.keptOutputFormat.bytesPerPixel
    }

    /// Built-in steps in hook order (docs/architecture/rendering.md#built-in-steps), with the nodes `builder` binds at their
    /// hooks; with `adjustment`, the `colorAdjust` step; with `overlay`, the `overlay` step; with `toneMap`, the graph
    /// tone maps in display-linear light and encodes for `output`; optional steps not in `supportedSteps` left out.
    /// Returns what tone maps: a `tonemap` node's id, or `bt2390` for the fallback.
    // swiftlint:disable:next function_parameter_count - What `compile` resolved; a helper deriving them from `input` copied it (+2.7% Micro `DisplayGraph.compile`).
    static func steps(
        for input: DisplayGraphInput,
        color: ColorInfo,
        adjustment: DisplayStep.ColorAdjust?,
        overlay: Bool,
        toneMap: DisplayStep.ToneMap?,
        drawable: (pixelFormat: DisplayPixelFormat, color: OutputColor),
        supportedSteps: SupportedSteps,
        into builder: inout StepBuilder
    ) -> String? {
        let output = drawable.color
        sourceSteps(for: input, color: color, adjustment: adjustment, into: &builder)
        builder.hook(.main)
        let light = scale(into: &builder, input: input, transfer: color.transfer, supportedSteps: supportedSteps)
        var toneMapper: String?
        if let toneMap {
            // The graph tone maps in display-linear light, which a scale node's light already is.
            if light == .gamma {
                builder.append(LogicalStep(operation: .linearize(.init(transfer: color.transfer)), size: input.outputSize))
            }
            // The tonemap hook exists only where the graph tone maps; a node there replaces the fallback.
            if let node = builder.hook(.tonemap, space: .linearRGB) {
                toneMapper = node.id
            } else {
                builder.append(LogicalStep(operation: .toneMap(toneMap), size: input.outputSize))
                toneMapper = "bt2390"
            }
            builder.append(LogicalStep(
                operation: .encode(.init(
                    sourcePrimaries: ColorApproximation.encodable(color.primaries),
                    primaries: output.primaries,
                    curve: encoding(after: toneMap)
                )),
                size: input.outputSize
            ))
        } else if light != .gamma {
            builder.append(LogicalStep(operation: .delinearize(.init(transfer: color.transfer)), size: input.outputSize))
        }
        builder.hook(.output)
        // After tone mapping, so overlays keep their own white; pointwise, so it joins the pass before.
        if overlay {
            builder.append(LogicalStep(
                operation: .overlay(.init(output: output)),
                size: input.outputSize
            ))
        }
        builder.hook(.overlay)
        dither(into: &builder, input: input, drawable: drawable.pixelFormat, supportedSteps: supportedSteps)
        return toneMapper
    }

    /// Appends the `dither` node or the built-in ordered dither where `render.dither` asks for it.
    static func dither(
        into builder: inout StepBuilder,
        input: DisplayGraphInput,
        drawable: DisplayPixelFormat,
        supportedSteps: SupportedSteps
    ) {
        let bitDepth = ditherDepth(input.options.dither, sourceBitDepth: input.source.pixelFormat.bitDepth, drawable: drawable, entries: builder.entries)
        guard let bitDepth else {
            builder.leaveOut(.dither, reason: "nothing to dither")
            return
        }
        guard builder.hook(.dither) == nil else { return }
        // `auto` spends no pass on the fallback: a node that ends the plan writes the target itself.
        if input.options.dither == .auto, builder.lastStep?.isolated == true, builder.lastStepWritesPicture { return }
        guard supportedSteps.contains(.dither) else { return }
        builder.append(LogicalStep(operation: .dither(.init(bitDepth: bitDepth)), size: input.outputSize))
    }

    /// Bits per channel to dither to, or `nil` for none (docs/architecture/rendering.md#built-in-steps): never into a
    /// floating-point drawable; with `auto` only where the picture has more precision than the drawable, which
    /// Minimal's steps keep at the source's.
    static func ditherDepth(_ choice: DitherChoice, sourceBitDepth: Int, drawable: DisplayPixelFormat, entries: [StepEntry]) -> Int? {
        guard let bits = drawable.fixedPointBitDepth else { return nil }
        switch choice {
        case .no:
            return nil
        case .ordered, .node:
            return bits
        case .auto:
            let processed = entries.contains { entry in
                guard case .step(let step) = entry else { return false }
                return switch step.operation {
                case .source(let steps): steps.colorAdjust != nil
                case .overlay: false
                case .scale(let sampler): sampler != nil
                default: true
                }
            }
            return processed || sourceBitDepth > bits ? bits : nil
        }
    }

    /// ADR 25 (docs/architecture.md#decisions): with one pass, redrawing from the source reads less than writing and
    /// reading `output` would; with more, a new overlay on the same frame redoes only the last steps.
    static func writesOutput(overlay: Bool, passCount: Int) -> Bool {
        overlay && passCount > 1
    }

    /// Largest aspect-preserving rectangle for `content` centered in `output`.
    public static func letterbox(_ content: PixelSize, in output: PixelSize) -> PixelRect {
        guard !content.isEmpty, !output.isEmpty else { return PixelRect(x: 0, y: 0, width: 0, height: 0) }
        let (cw, ch) = (Int64(content.width), Int64(content.height))
        let (ow, oh) = (Int64(output.width), Int64(output.height))
        var width = ow
        var height = oh
        if ow * ch <= oh * cw {
            height = min(oh, (ow * ch * 2 + cw) / (cw * 2))
        } else {
            width = min(ow, (oh * cw * 2 + ch) / (ch * 2))
        }
        return PixelRect(x: Int((ow - width) / 2), y: Int((oh - height) / 2), width: Int(width), height: Int(height))
    }

    static func byteCount(_ texture: DisplayTexture) -> Int {
        texture.size.area * texture.pixelFormat.bytesPerPixel
    }

    /// Most texture bytes alive during one pass; each texture lives from the pass that writes it to the last that reads
    /// it, and a node's scratch textures during its pass, so the rest can alias.
    static func textureBytesPeak(_ plan: DisplayPlan) -> Int {
        var peak = 0
        for pass in plan.passes.indices {
            var alive = 0
            if case .node(let node) = plan.passes[pass] {
                alive = node.scratch.reduce(0) { $0 + $1.size.area * $1.format.bytesPerPixel }
            }
            for texture in plan.textures where plan.lifetime(of: texture.name)?.contains(pass) == true {
                alive += byteCount(texture)
            }
            peak = max(peak, alive)
        }
        return peak
    }
}
