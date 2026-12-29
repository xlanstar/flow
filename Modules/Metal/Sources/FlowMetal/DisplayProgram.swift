import FlowMedia
import FlowModuleAPI
import FlowShaderABI
import simd

/// What the kernel needs to run one `FusedPass`: its `KernelVariant` and uniforms (docs/architecture/rendering.md#displayruntime).
struct DisplayProgram {
    let pixelFormat: VideoPixelFormat
    let input: KernelInput
    let planes: KernelPlanes
    /// The plane `uniforms` takes the chroma size from.
    let chromaPlane: Int
    /// `DisplayUniforms.sample`.
    let sampleParameters: SIMD4<Float>
    var matrix: KernelMatrix
    var fullRange: Bool
    let chromaLocation: ChromaLocation
    /// Luma samples per chroma sample (x, y), and the chroma location offset in chroma texels; fixed per program so
    /// `uniforms` only divides by plane sizes.
    let chromaFactor: SIMD2<Float>
    let chromaOffset: SIMD2<Float>
    let rotation: Rotation
    let mirrored: Bool
    /// Affine rows of `lumaTransform(rotation:mirrored:)`, less the input's offset; fixed per program, so `uniforms`
    /// only copies them.
    let lumaX: SIMD4<Float>
    let lumaY: SIMD4<Float>
    /// Where the picture goes in what the pass writes: the plan's destination with `scale`, the whole texture without.
    var destination: PixelRect
    var toneMap = false
    /// `DisplayUniforms.toneMap` for a fixed target peak.
    var toneMapParameters = SIMD4<Float>.zero
    /// The source peak as a PQ signal, when the target peak follows `VSyncTiming.headroom` (`toneMapParameters(headroom:)`).
    var headroomSourcePQ: Double?
    var encode = KernelTransfer.none
    /// `DisplayUniforms.toOutputR`, `toOutputG`, `toOutputB`.
    var toOutputR = SIMD4<Float>.zero
    var toOutputG = SIMD4<Float>.zero
    var toOutputB = SIMD4<Float>.zero
    var adjust = KernelTransfer.none
    /// `DisplayUniforms.adjust`.
    var adjustParameters = SIMD4<Float>.zero
    /// How a drawn overlay is encoded; `.none` without an `overlay` step.
    var overlay = KernelTransfer.none
    /// `OverlayUniforms` but `rect`: linear BT.709 → output primaries, and white.
    var overlayColor = OverlayUniforms(rect: .zero, toOutputR: .zero, toOutputG: .zero, toOutputB: .zero, params: .zero)
    /// The pass writes a fixed-point drawable: the overlay blends over the picture clamped as the drawable holds it.
    let clampsUnderOverlay: Bool
    /// Also writes the picture before the overlay to the kept `OUTPUT` (`DisplayPlan.writesOutput`).
    let writesOutput: Bool
    /// Around a scale node: the source's transfer function, or `.none` without the step.
    var linearize = KernelTransfer.none
    var sigmoidize = false
    var unsigmoidize = false
    var delinearize = KernelTransfer.none
    /// `DisplayUniforms.sigmoid`.
    var sigmoidParameters = SIMD4<Float>.zero
    /// Bits per channel of the ordered dither into the target; 0 without a `dither` step.
    var dither = 0
    /// The sampler node that fetches the input (`DisplayStep.Node.index`), alone or as `scale`'s filter.
    let sampler: Int?
    // Last, so the fields `uniforms` reads every frame keep their offsets within a load's immediate.
    /// Planes a node wrote, which the pass reads in place of the decoded ones.
    let planeTextures: KernelPlaneTextures
    let merge: KernelMerge

    /// The plan's only pass, which must be fused and write the target (tests and benchmarks of one-pass plans).
    init(_ plan: DisplayPlan) throws(MetalError) {
        guard plan.passes.count == 1, case .fused(let pass) = plan.passes[0], pass.output == .target else {
            throw .unsupportedPlan("\(plan.passes.count) passes")
        }
        self.init(plan, pass: pass)
    }

    /// `pass` of `plan`, which meets the plan invariants (docs/architecture/rendering.md#plan-invariants).
    init(_ plan: DisplayPlan, pass: FusedPass, writesOutput: Bool = false) {
        let format = plan.source.pixelFormat
        let subsampling = format.chromaSubsampling
        var source: FusedPass.SourceSteps?
        var (matrix, location) = (KernelMatrix.bt709, plan.source.color.chromaLocation)
        var (input, merge, sourcePlanes) = (KernelInput.planes, KernelMerge.none, FusedPass.SourcePlanes?.none)
        switch pass.fetch {
        case .source(let steps):
            (sampler, source) = (nil, steps)
            matrix = KernelMatrix(steps.yuvToRGB.matrix)
            location = steps.chromaUpsample?.location ?? location
        case .sourceTextures(let steps, let planes):
            (sampler, source, sourcePlanes) = (nil, steps, planes)
            matrix = KernelMatrix(steps.yuvToRGB.matrix)
            location = steps.chromaUpsample?.location ?? location
            if case .native = planes { input = .native }
        case .planes(let planes):
            (sampler, merge, sourcePlanes) = (nil, KernelMerge(planes.output), planes.planes)
            location = planes.chromaUpsample?.location ?? location
        case .texture:
            (input, sampler) = (.rgb, nil)
        case .sampler(let node, _):
            (input, sampler) = (.rgb, node.index)
        }
        self.input = input
        self.merge = merge
        let textures = PlaneAlignment.textures(sourcePlanes, merge: merge)
        planeTextures = textures.kernel
        let lumaTexture = textures.luma
        pixelFormat = format
        planes = textures.kernel.contains(.chroma) ? .biPlanar : KernelPlanes(format.planeLayout)
        chromaPlane = (0..<format.planeLayout.planeCount).first(where: format.planeLayout.isChroma(plane:)) ?? 0
        sampleParameters = SIMD4(Self.codeScale(format), 0, 0, 0)
        self.matrix = matrix
        fullRange = source?.yuvToRGB.range == .full
        chromaLocation = location
        chromaFactor = SIMD2(Float(subsampling?.horizontalFactor ?? 1), Float(subsampling?.verticalFactor ?? 1))
        chromaOffset = Self.chromaOffset(location, subsampling: subsampling)
        // Only `scale` rotates and places the picture; other passes map their input onto the whole output 1:1.
        let scales = pass.scale
        rotation = scales ? plan.geometry.rotation : .none
        mirrored = scales && plan.geometry.mirrored
        var (lumaX, lumaY) = Self.lumaTransform(rotation: rotation, mirrored: mirrored)
        if scales, let name = pass.fetch.input ?? lumaTexture, let offset = plan.texture(name)?.transform.offset {
            // The scaler compensates the input's offset (docs/architecture/rendering.md#hook-points).
            lumaX.z -= Float(offset.x)
            lumaY.z -= Float(offset.y)
        }
        (self.lumaX, self.lumaY) = (lumaX, lumaY)
        let outputSize = Self.size(of: pass.output, in: plan)
        destination = scales ? plan.geometry.destination : PixelRect(x: 0, y: 0, width: outputSize.width, height: outputSize.height)
        self.writesOutput = writesOutput
        clampsUnderOverlay = pass.output == .target && plan.output.pixelFormat.fixedPointBitDepth != nil
        setLight(pass, adjustment: source?.colorAdjust)
        setOutputSteps(pass)
    }

    /// The color adjustment and light steps' kernel switches and parameters.
    private mutating func setLight(_ pass: FusedPass, adjustment: DisplayStep.ColorAdjust?) {
        if let adjustment {
            adjust = KernelTransfer(adjustment.transfer)
            adjustParameters = Self.adjustParameters(adjustment)
        }
        if let value = pass.linearize {
            linearize = KernelTransfer(value.transfer)
        }
        // One `sigmoid` uniform serves both: the invariants keep them out of one pass.
        if let value = pass.sigmoidize {
            sigmoidize = true
            sigmoidParameters = Self.sigmoidParameters(value)
        }
        if let value = pass.unsigmoidize {
            unsigmoidize = true
            sigmoidParameters = Self.sigmoidParameters(value)
        }
        if let value = pass.delinearize {
            delinearize = KernelTransfer(value.transfer)
        }
    }

    /// The steps after the light steps: their kernel switches and parameters.
    private mutating func setOutputSteps(_ pass: FusedPass) {
        if let toneMapping = pass.toneMap {
            toneMap = true
            let eetf = toneMapping.eetf(targetPeak: toneMapping.targetPeak ?? DisplayStep.sdrWhite)
            toneMapParameters = Self.toneMapParameters(eetf)
            if toneMapping.targetPeak == nil { headroomSourcePQ = eetf.sourceSignal }
        }
        if let encoding = pass.encode {
            encode = KernelTransfer(encoding.curve)
            let rows = Self.rows(encoding.sourcePrimaries.conversion(to: encoding.primaries))
            (toOutputR, toOutputG, toOutputB) = (rows[0], rows[1], rows[2])
        }
        if let value = pass.overlay {
            overlay = KernelTransfer(value.curve)
            overlayColor = Self.overlayColor(value)
        }
        if let value = pass.dither {
            dither = value.bitDepth
        }
    }

    /// `DisplayUniforms.sigmoid` for `sigmoid`.
    private static func sigmoidParameters(_ sigmoid: DisplayStep.Sigmoid) -> SIMD4<Float> {
        let (offset, scale) = sigmoid.normalization
        return SIMD4(Float(sigmoid.center), Float(sigmoid.slope), Float(offset), Float(scale))
    }

    /// The size `output` has: the plan's output, or its texture's.
    static func size(of output: PassOutput, in plan: DisplayPlan) -> PixelSize {
        switch output {
        case .target: return plan.output.size
        case .texture(let name):
            guard let texture = plan.texture(name) else { preconditionFailure("Pass output \(name) is in the texture table") }
            return texture.size
        }
    }

    /// What scales a decoded plane's normalized samples to normalized code values (mpv `NAME_mul`).
    static func decodedMultiplier(_ format: VideoPixelFormat) -> Float {
        codeScale(format) / Float((1 << format.bitDepth) - 1)
    }

    /// Code value of a normalized unorm sample: the sample's maximum over the shift of the bits within it.
    static func codeScale(_ format: VideoPixelFormat) -> Float {
        let sampleBits = format.bytesPerSample * 8
        let shift = switch format.alignment {
        case .high: sampleBits - format.bitDepth
        case .low: 0
        }
        return Float((1 << sampleBits) - 1) / Float(1 << shift)
    }
}

/// How a pass reading textures in place of the decoded planes maps chroma (docs/architecture/rendering.md#hook-points).
/// Apart from `DisplayProgram`, whose per-frame uniforms copy it whole.
struct PlaneAlignment {
    /// Chroma at luma size, sampled at luma coordinates; else as the decoded chroma, from the decoded sizes.
    let alignsChroma: Bool
    /// Where the luma texture's samples sit (`DisplayTexture.transform`).
    let luma: SIMD2<Float>
    /// Where the chroma texture's samples sit, the source's chroma location included; `nil` for the decoded chroma.
    let chroma: SIMD2<Float>?

    /// For a fetch of `plan` from textures in place of the planes; `nil` for others.
    init?(_ fetch: FusedPass.Fetch, in plan: DisplayPlan) {
        let planes: FusedPass.SourcePlanes
        var merge = KernelMerge.none
        switch fetch {
        case .sourceTextures(let steps, let sourcePlanes):
            planes = sourcePlanes
            alignsChroma = steps.chromaUpsample == nil
        case .planes(let planeMerge):
            (planes, merge) = (planeMerge.planes, KernelMerge(planeMerge.output))
            alignsChroma = planeMerge.chromaUpsample == nil
        case .source, .texture, .sampler:
            return nil
        }
        func offset(_ name: DisplayTextureName?) -> SIMD2<Float> {
            SIMD2<Float>(name.flatMap { plan.texture($0)?.transform.offset } ?? .zero)
        }
        let chroma: DisplayTextureName? = if case .separate(_, let chroma) = planes { chroma } else { nil }
        luma = offset(Self.textures(planes, merge: merge).luma)
        self.chroma = chroma.map(offset)
    }

    /// The textures of `planes` the kernel reads, and the one with luma, `NATIVE` included; a merge of chroma alone reads
    /// no luma.
    static func textures(_ planes: FusedPass.SourcePlanes?, merge: KernelMerge) -> (kernel: KernelPlaneTextures, luma: DisplayTextureName?) {
        if case .native(let name) = planes { return ([], name) }
        guard case .separate(let luma, let chroma) = planes else { return ([], nil) }
        var textures: KernelPlaneTextures = chroma == nil ? [] : .chroma
        guard luma.decodedPlane == nil, merge != .chroma else { return (textures, nil) }
        textures.insert(.luma)
        return (textures, luma)
    }
}

extension PlaneAlignment {
    /// `DisplayUniforms.chroma` for textures in place of the planes, from `decoded`, that of the decoded planes: at the
    /// source position of the luma texture's coordinate, less where the chroma texture's samples sit.
    func chroma(_ decoded: SIMD4<Float>) -> SIMD4<Float> {
        let scale = alignsChroma ? SIMD2<Float>(1, 1) : decoded.lowHalf
        // The decoded chroma sits at the source's chroma location, which `decoded` adds.
        let chroma = chroma ?? (alignsChroma ? .zero : -decoded.highHalf)
        return SIMD4(lowHalf: scale, highHalf: luma * scale - chroma)
    }
}

extension DisplayProgram {
    /// `DisplayUniforms.adjust`: saturation, contrast, brightness, 1 / gamma.
    static func adjustParameters(_ adjustment: DisplayStep.ColorAdjust) -> SIMD4<Float> {
        SIMD4(Float(adjustment.saturation), Float(adjustment.contrast), Float(adjustment.brightness), Float(1 / adjustment.gamma))
    }

    /// `OverlayUniforms` but `rect` for `step`.
    static func overlayColor(_ step: DisplayStep.Overlay) -> OverlayUniforms {
        let rows = rows(ColorPrimaries.bt709.conversion(to: step.primaries))
        return OverlayUniforms(
            rect: .zero,
            toOutputR: rows[0],
            toOutputG: rows[1],
            toOutputB: rows[2],
            // Linear outputs take SDR white as 1, PQ and HLG 10000 cd/m².
            params: SIMD4(Float(step.hdrWhite / (step.curve == .linear ? DisplayStep.sdrWhite : 10_000)), 0, 0, 0)
        )
    }

    /// Rows of `matrix`, as the shader takes them (simd matrices are column-major); the identity for `nil`, which the
    /// plan rules out (docs/architecture/rendering.md#plan-invariants).
    static func rows(_ matrix: simd_double3x3?) -> [SIMD4<Float>] {
        let rows = (matrix ?? matrix_identity_double3x3).transpose
        return (0..<3).map { SIMD4(SIMD3<Float>(rows[$0]), 0) }
    }

    /// `DisplayUniforms.toneMap` for `eetf`.
    static func toneMapParameters(_ eetf: DisplayStep.EETF) -> SIMD4<Float> {
        SIMD4(Float(eetf.sourceSignal), Float(eetf.maxLuminance), Float(eetf.kneeStart), 0)
    }

    /// `DisplayUniforms.toneMap` for a display at `headroom`; the fixed ones without a headroom target.
    func toneMapParameters(headroom: Double) -> SIMD4<Float> {
        guard let headroomSourcePQ else { return toneMapParameters }
        return Self.toneMapParameters(.init(sourceSignal: headroomSourcePQ, targetPeak: max(headroom, 1) * DisplayStep.sdrWhite))
    }

    /// The pipeline for frames without an overlay, of a program without `sampler`.
    var variant: KernelVariant { variant(functionKey: nil) }

    /// The pipeline for frames with an overlay, of a program without `sampler`; `nil` without an `overlay` step.
    var overlayVariant: KernelVariant? { overlayVariant(functionKey: nil) }

    /// The pipeline for frames without an overlay; `functionKey` is `Metal4SamplerNode.functionKey` of `sampler`, which a
    /// program with one must name.
    func variant(functionKey: String?) -> KernelVariant {
        precondition((sampler == nil) == (functionKey == nil), "A sampler's pass links its function")
        var variant = if input == .rgb {
            KernelVariant.rgb(writesOutput: writesOutput)
        } else {
            KernelVariant(
                input: input,
                planes: planes,
                matrix: matrix,
                fullRange: fullRange,
                bitDepth: pixelFormat.bitDepth,
                adjust: adjust,
                writesOutput: writesOutput
            )
        }
        variant.sampler = functionKey
        variant.planeTextures = planeTextures
        variant.merge = merge
        return variant.light(of: self)
    }

    /// The pipeline for frames with an overlay; `nil` without an `overlay` step.
    func overlayVariant(functionKey: String?) -> KernelVariant? {
        guard overlay != .none else { return nil }
        var variant = variant(functionKey: functionKey)
        variant.overlay = overlay
        variant.clampsUnderOverlay = clampsUnderOverlay
        return variant
    }

    /// `DisplayUniforms.sample` of a sampler's pass: zw, `flow_sample`'s `scale`, the input texels per target pixel along
    /// each input axis of `uniforms`' mapping from the sampler's input of size `input`.
    static func sampleUniform(_ uniforms: DisplayUniforms, samplerInput input: PixelSize) -> SIMD4<Float> {
        let pixel = 1 / SIMD2(uniforms.destination.z, uniforms.destination.w)
        let x = SIMD2(uniforms.lumaX.x, uniforms.lumaX.y) * pixel
        let y = SIMD2(uniforms.lumaY.x, uniforms.lumaY.y) * pixel
        let scale = SIMD2((x * x).sum().squareRoot(), (y * y).sum().squareRoot()) * SIMD2(Float(input.width), Float(input.height))
        return SIMD4(uniforms.sample.x, uniforms.sample.y, scale.x, scale.y)
    }

    /// `OverlayUniforms` for `overlay` on a target of size `target`; its rectangle scales with the target like the
    /// destination (docs/architecture/subtitles.md#contract).
    func overlayUniforms(_ overlay: OverlayFrame, target: PixelSize) -> OverlayUniforms {
        var uniforms = overlayColor
        uniforms.rect = Self.fit(overlay.rect, drawnIn: overlay.target.size, into: target)
        return uniforms
    }

    /// Stored-picture coordinates as affine rows over the destination (u, v ∈ [0, 1]):
    /// undo the clockwise rotation, then the horizontal mirror (FrameGeometry order: mirror, then rotate).
    static func lumaTransform(rotation: Rotation, mirrored: Bool) -> (x: SIMD4<Float>, y: SIMD4<Float>) {
        // Element initializers, not array literals, which allocate in unoptimized builds.
        var (x, y): (SIMD4<Float>, SIMD4<Float>) = switch rotation {
        case .none: (SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0))
        case .clockwise90: (SIMD4(0, 1, 0, 0), SIMD4(-1, 0, 1, 0))
        case .clockwise180: (SIMD4(-1, 0, 1, 0), SIMD4(0, -1, 1, 0))
        case .clockwise270: (SIMD4(0, -1, 1, 0), SIMD4(1, 0, 0, 0))
        }
        if mirrored { x = SIMD4(-x.x, -x.y, 1 - x.z, 0) }
        return (x, y)
    }

    /// Uniforms for luma and chroma planes of the given sizes, drawn on a display at `headroom`.
    func uniforms(luma: PixelSize, chroma chromaSize: PixelSize, headroom: Double = 1) -> DisplayUniforms {
        let chromaPlane = SIMD2(Float(chromaSize.width), Float(chromaSize.height))
        let lumaPlane = SIMD2(Float(luma.width), Float(luma.height))
        let chroma = SIMD4(lowHalf: lumaPlane / (chromaFactor * chromaPlane), highHalf: chromaOffset / chromaPlane)
        return DisplayUniforms(
            destination: SIMD4(Float(destination.x), Float(destination.y), Float(destination.width), Float(destination.height)),
            lumaX: lumaX,
            lumaY: lumaY,
            chroma: chroma,
            toneMap: headroomSourcePQ == nil ? toneMapParameters : toneMapParameters(headroom: headroom),
            adjust: adjustParameters,
            sample: sampleParameters,
            sigmoid: sigmoidParameters,
            toOutputR: toOutputR,
            toOutputG: toOutputG,
            toOutputB: toOutputB
        )
    }

    /// Offset in chroma texels of `location` for `subsampling`; none without subsampling.
    static func chromaOffset(_ location: ChromaLocation, subsampling: ChromaSubsampling?) -> SIMD2<Float> {
        subsampling.map { SIMD2<Float>(DisplayStep.ChromaUpsample(subsampling: $0, location: location).offset) } ?? .zero
    }

    /// `rect` of a frame of size `drawn`, with the frame scaled uniformly to fit `target` and centered: an overlay drawn
    /// for an earlier target is letterboxed, not stretched (docs/architecture/subtitles.md#contract).
    static func fit(_ rect: PixelRect, drawnIn drawn: PixelSize, into target: PixelSize) -> SIMD4<Float> {
        guard drawn.width > 0, drawn.height > 0, drawn != target else {
            return SIMD4(Float(rect.x), Float(rect.y), Float(rect.width), Float(rect.height))
        }
        let scale = min(Float(target.width) / Float(drawn.width), Float(target.height) / Float(drawn.height))
        let x = (Float(target.width) - Float(drawn.width) * scale) / 2
        let y = (Float(target.height) - Float(drawn.height) * scale) / 2
        return SIMD4(x + Float(rect.x) * scale, y + Float(rect.y) * scale, Float(rect.width) * scale, Float(rect.height) * scale)
    }
}
