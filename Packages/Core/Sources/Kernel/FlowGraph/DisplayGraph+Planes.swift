import FlowMedia
import FlowModuleAPI

extension DisplayGraph {
    /// Steps to the `main` hook: the source planes, through the plane hooks, to R'G'B' at luma size, with `adjustment`.
    static func sourceSteps(
        for input: DisplayGraphInput,
        color: ColorInfo,
        adjustment: DisplayStep.ColorAdjust?,
        into builder: inout StepBuilder
    ) {
        let format = input.source.pixelFormat
        // Chroma at luma size, or none (luma only), needs no upsampling (docs/architecture/rendering.md#built-in-steps).
        let subsampling = format.chromaSubsampling.flatMap { $0 == .yuv444 ? nil : $0 }
        var steps = FusedPass.SourceSteps(
            chromaUpsample: subsampling.map { .init(subsampling: $0, location: color.chromaLocation) },
            yuvToRGB: .init(matrix: ColorApproximation.matrix(color.matrix, format: format), range: color.range, bitDepth: format.bitDepth),
            colorAdjust: adjustment
        )
        var planes: PlaneInput?
        if steps.yuvToRGB.matrix == .identity {
            // Nodes there read Y'CbCr, which R'G'B' has not (docs/architecture/rendering.md#hook-points).
            for hook in PlaneStage.hooks {
                builder.leaveOut(every: hook, reason: "\(format) holds R'G'B'")
            }
        } else if builder.scheduler.pendingCount > 0 {
            var stage = PlaneStage(source: input.source, location: color.chromaLocation)
            planes = stage.steps(into: &builder)
        }
        guard let planes else {
            builder.append(LogicalStep(operation: .source(steps), size: input.source.size))
            return
        }
        steps.chromaUpsample = planes.chromaUpsample
        let luma = planes.luma
        builder.append(
            LogicalStep(operation: .source(steps), size: luma.texture.size, transform: luma.transform),
            references: StepReferences(planes: planes.refs)
        )
        builder.spec = NodeSpec(texture: TextureSpec(size: luma.texture.size, pixelFormat: intermediateFormat), transform: luma.transform)
    }
}

/// What the `source` step reads after the plane hooks.
struct PlaneInput {
    var refs: PlaneRefs
    /// Of the luma it reads, or `NATIVE`: the size and offset of the picture at `main`.
    var luma: NodeSpec
    var chromaUpsample: DisplayStep.ChromaUpsample?
}

/// The plane hooks (docs/architecture/rendering.md#hook-points): nodes at `plane`, `plane-scaled`, and `native`, and the
/// merges they, or bindings of `CHROMA`, `CHROMA_SCALED`, and `NATIVE`, need. Nothing when no node needs them.
struct PlaneStage {
    typealias Picture = StepBuilder.Picture

    let source: StreamSpec
    let location: ChromaLocation
    private var format: VideoPixelFormat { source.pixelFormat }
    private var layout: VideoPixelFormat.PlaneLayout { format.planeLayout }
    private var chromaSize: PixelSize { format.chromaSubsampling?.chromaSize(for: source.size) ?? source.size }
    private var luma: Picture
    /// `nil` for the decoded planes of a frame with Cb and Cr apart, or for none.
    private var chroma: Picture?

    init(source: StreamSpec, location: ChromaLocation) {
        self.source = source
        self.location = location
        luma = Picture(ref: .decoded(0), spec: Self.spec(source.size, .r16Float))
        let format = source.pixelFormat
        let chromaSize = format.chromaSubsampling?.chromaSize(for: source.size) ?? source.size
        let transform = Self.chromaTransform(format, location: location, chromaSize: chromaSize)
        chroma = format.planeLayout == .biPlanar ? Picture(ref: .decoded(1), spec: Self.spec(chromaSize, DisplayGraph.chromaFormat, transform: transform)) : nil
    }

    /// Where subsampled chroma's samples sit, so nodes at `plane(chroma)` and bindings of `CHROMA` place them as
    /// libplacebo does.
    static func chromaTransform(_ format: VideoPixelFormat, location: ChromaLocation, chromaSize: PixelSize) -> TextureTransform {
        guard let subsampling = format.chromaSubsampling else { return .identity }
        return DisplayStep.ChromaUpsample(subsampling: subsampling, location: location).transform(chromaSize: chromaSize)
    }

    /// `plane`, `plane-scaled`, and `native`.
    static let hooks = VideoPlane.allCases.map(Hook.plane) + VideoPlane.allCases.map(Hook.planeScaled) + [.native]

    /// Appends the hooks' steps; returns what the `source` step then reads, `nil` for the decoded planes.
    mutating func steps(into builder: inout StepBuilder) -> PlaneInput? {
        guard builder.scheduler.pendingCount > 0 else { return nil }
        guard Self.hooks.contains(where: { Self.wanted($0, by: builder.scheduler) }) else {
            // Bindings of the decoded planes still resolve.
            builder.name(.luma, luma)
            if let chroma { builder.name(.chroma, chroma) }
            return nil
        }
        luma = builder.planeHook(.plane(.luma), luma)
        chromaPlane(into: &builder)
        for plane in [VideoPlane.alpha, .rgb, .xyz] {
            builder.leaveOut(.plane(plane), reason: "\(format) has no \(plane) plane")
        }
        builder.leaveOut(.planeScaled(.luma), reason: "luma is at luma size")
        scaledChroma(into: &builder)
        for plane in [VideoPlane.alpha, .rgb, .xyz] {
            builder.leaveOut(.planeScaled(plane), reason: "\(format) has no \(plane) plane")
        }
        let (chromaRef, upsample) = chromaInput()
        guard Self.wanted(.native, by: builder.scheduler) else {
            builder.leaveOut(.native, reason: "nothing hooks or binds it")
            let refs = PlaneRefs.separate(luma: luma.ref, chroma: chromaRef)
            return refs.isDecoded ? nil : PlaneInput(refs: refs, luma: luma.spec, chromaUpsample: upsample)
        }
        let merged = builder.appendPlanes(LogicalStep(
            operation: .planes(.native, chromaUpsample: upsample),
            size: luma.spec.texture.size,
            transform: luma.spec.transform
        ), planes: .separate(luma: luma.ref, chroma: chromaRef), writing: .native)
        let native = builder.planeHook(.native, merged)
        return PlaneInput(refs: .native(native.ref), luma: native.spec, chromaUpsample: nil)
    }

    /// `plane(chroma)`, after merging Cb and Cr of two planes into one texture as mpv does.
    private mutating func chromaPlane(into builder: inout StepBuilder) {
        switch layout {
        case .luma:
            builder.leaveOut(.plane(.chroma), reason: "\(format) has no chroma plane")
        case .biPlanar:
            chroma = chroma.map { builder.planeHook(.plane(.chroma), $0) }
        case .triPlanar:
            guard Self.wanted(.plane(.chroma), by: builder.scheduler) else { return }
            let merged = builder.appendPlanes(
                LogicalStep(
                    operation: .planes(.chroma, chromaUpsample: nil),
                    size: chromaSize,
                    format: DisplayGraph.chromaFormat,
                    transform: Self.chromaTransform(format, location: location, chromaSize: chromaSize)
                ),
                planes: .separate(luma: .decoded(0), chroma: nil),
                writing: .chroma
            )
            chroma = builder.planeHook(.plane(.chroma), merged)
        }
    }

    /// `plane-scaled(chroma)`: chroma upsampled to luma size, unless one texture is already at it.
    private mutating func scaledChroma(into builder: inout StepBuilder) {
        guard layout != .luma, Self.wanted(.planeScaled(.chroma), by: builder.scheduler) else {
            let reason = layout == .luma ? "\(format) has no chroma plane" : "nothing hooks or binds it"
            builder.leaveOut(.planeScaled(.chroma), reason: reason)
            return
        }
        let (ref, upsample) = chromaInput()
        let scaled = if let chroma, upsample == nil {
            chroma
        } else {
            builder.appendPlanes(LogicalStep(
                operation: .planes(.chroma, chromaUpsample: upsample),
                size: luma.spec.texture.size,
                format: DisplayGraph.chromaFormat,
                transform: luma.spec.transform
            ), planes: .separate(luma: luma.ref, chroma: ref), writing: .chromaScaled)
        }
        chroma = builder.planeHook(.planeScaled(.chroma), scaled)
    }

    /// Chroma as a fetch reads it, `nil` for the decoded planes, and its upsampling to luma size.
    private func chromaInput() -> (ref: PictureRef?, upsample: DisplayStep.ChromaUpsample?) {
        guard layout != .luma else { return (nil, nil) }
        let ref = chroma.flatMap { $0.ref == .decoded(1) ? nil : $0.ref }
        let size = chroma?.spec.texture.size ?? chromaSize
        guard size != luma.spec.texture.size, let subsampling = format.chromaSubsampling else { return (ref, nil) }
        return (ref, DisplayStep.ChromaUpsample(subsampling: subsampling, location: location))
    }

    /// A node at `hook` is still to place, or binds its texture.
    private static func wanted(_ hook: Hook, by scheduler: NodeScheduler) -> Bool {
        scheduler.hasPending(at: hook) || hook.boundTexture.map { scheduler.binds($0, after: hook) } == true
    }

    /// A plane as a node reads it: normalized, at shader precision.
    private static func spec(_ size: PixelSize, _ format: TextureFormat, transform: TextureTransform = .identity) -> NodeSpec {
        NodeSpec(texture: TextureSpec(size: size, pixelFormat: format), transform: transform)
    }
}
