import Darwin
public import FlowMedia

/// Compiled Display Graph: what the `DisplayRuntime` encodes each frame (docs/architecture/rendering.md#display-graph).
///
/// Produced by `FlowGraph`, with its cost apart (docs/architecture/rendering.md#compilation).
public struct DisplayPlan: Sendable, Equatable {
    /// Decoded frames the plan expects.
    public struct Source: Sendable, Equatable {
        /// Stored picture size (before geometry).
        public var size: PixelSize
        public var pixelFormat: VideoPixelFormat
        /// With unspecified fields resolved.
        public var color: ColorInfo

        public init(size: PixelSize, pixelFormat: VideoPixelFormat, color: ColorInfo) {
            self.size = size
            self.pixelFormat = pixelFormat
            self.color = color
        }
    }

    /// The drawable; the presenter applies its format and color.
    public struct Output: Sendable, Equatable {
        public var size: PixelSize
        public var pixelFormat: DisplayPixelFormat
        public var color: OutputColor

        public init(size: PixelSize, pixelFormat: DisplayPixelFormat, color: OutputColor) {
            self.size = size
            self.pixelFormat = pixelFormat
            self.color = color
        }
    }

    /// Placement of the picture in the output.
    public struct Geometry: Sendable, Equatable {
        /// Frame rotation combined with `video.rotate`.
        public var rotation: Rotation
        /// Horizontal flip of the stored picture, applied before `rotation`.
        public var mirrored: Bool
        /// Upright size after pixel aspect ratio and rotation.
        public var displaySize: PixelSize
        /// Letterboxed, aspect-preserving rectangle inside the output; the rest is black.
        public var destination: PixelRect

        public init(rotation: Rotation, mirrored: Bool, displaySize: PixelSize, destination: PixelRect) {
            self.rotation = rotation
            self.mirrored = mirrored
            self.displaySize = displaySize
            self.destination = destination
        }
    }

    public var source: Source
    public var output: Output
    public var geometry: Geometry
    public var passes: [DisplayPass]
    /// Texture table (docs/architecture/rendering.md#texture-table): what passes write for later ones, in pass order; names are
    /// unique.
    public var textures: [DisplayTexture]
    /// Whether the pass with the `overlay` step also writes the picture before it to `DisplayTextureName.output`, kept
    /// across frames and not in `textures`, so a redraw for a new overlay on an unchanged frame runs only
    /// `redrawPasses` (ADR 25, docs/architecture.md#decisions): with an `overlay` step and more than one pass.
    public var writesOutput: Bool

    /// With `writesOutput`, the passes that redraw a new overlay on an unchanged frame: from the pass with the `overlay`
    /// step on, that pass reading the kept `DisplayTextureName.output` and running only its `overlay` and `dither`.
    /// Empty otherwise.
    public var redrawPasses: [DisplayPass] {
        guard writesOutput,
              let first = passes.firstIndex(where: { $0.overlay != nil }),
              case .fused(let pass) = passes[first]
        else { return [] }
        let redraw = FusedPass(fetch: .texture(.output), overlay: pass.overlay, dither: pass.dither, output: pass.output)
        return [.fused(redraw)] + passes[(first + 1)...]
    }

    /// Format of the kept `DisplayTextureName.output` (`writesOutput`): the picture before the overlay. `rgb10a2Unorm`
    /// when the pass with the `overlay` step writes a `bgra8Unorm` drawable, which blends over the picture clamped
    /// anyway, with 2 bits more than the drawable for its dither (docs/architecture/rendering.md#pass-splitting); else
    /// `rgba16Float`, at shader precision.
    public var keptOutputFormat: DisplayPixelFormat {
        let overlayPass = passes.first { $0.overlay != nil }
        return output.pixelFormat == .bgra8Unorm && overlayPass?.output == .target ? .rgb10a2Unorm : .rgba16Float
    }

    /// Passes from the one that writes `name` to the last that reads it (docs/architecture/rendering.md#texture-table); `nil`
    /// if no pass writes it. Textures whose lifetimes do not overlap may share memory.
    public func lifetime(of name: DisplayTextureName) -> ClosedRange<Int>? {
        guard let first = passes.firstIndex(where: { $0.output == .texture(name) }) else { return nil }
        let last = passes.lastIndex { $0.reads(name) } ?? first
        return first...max(first, last)
    }

    public init(
        source: Source,
        output: Output,
        geometry: Geometry,
        passes: [DisplayPass],
        textures: [DisplayTexture] = [],
        writesOutput: Bool = false
    ) {
        self.source = source
        self.output = output
        self.geometry = geometry
        self.passes = passes
        self.textures = textures
        self.writesOutput = writesOutput
    }

    /// Whether the picture depends on `VSyncTiming.headroom`: the graph tone maps to the display's current headroom for
    /// an extended-range drawable the compositor does not tone map. The core then draws again when it changes.
    public var followsHeadroom: Bool {
        output.color.dynamicRange == .extended && output.color.toneMapping == .none
    }

    /// The entry of `textures` named `name`.
    public func texture(_ name: DisplayTextureName) -> DisplayTexture? {
        textures.first { $0.name == name }
    }
}

/// One GPU pass (docs/architecture/rendering.md#pass-splitting).
public enum DisplayPass: Sendable, Equatable {
    /// Built-in steps, after a sampler node if any, fused into one kernel; intermediate values stay in registers.
    case fused(FusedPass)
    /// A module's node alone in its pass.
    case node(NodePass)

    public var output: PassOutput {
        switch self {
        case .fused(let pass): pass.output
        case .node(let pass): pass.output
        }
    }

    /// The texture it reads, of `DisplayPlan.textures` or the kept `DisplayTextureName.output`, or a decoded plane
    /// (`DisplayTextureName.plane(_:)`) a node reads; `nil` for a fetch of the planes. A node's is read only with
    /// `DisplayStep.Node.readsInput`.
    public var input: DisplayTextureName? {
        switch self {
        case .fused(let pass): pass.fetch.input
        case .node(let pass): pass.input
        }
    }

    /// Every texture it reads: `input` (a node's only with `DisplayStep.Node.readsInput`), the textures a fetch reads in
    /// place of decoded planes, and a node's bindings; decoded planes included.
    public var reads: [DisplayTextureName] {
        switch self {
        case .fused(let pass): pass.fetch.reads
        case .node(let pass): pass.node.readsInput ? [pass.input] + pass.bindings : pass.bindings
        }
    }

    /// Whether `reads` has `name`.
    public func reads(_ name: DisplayTextureName) -> Bool {
        switch self {
        case .fused(let pass): pass.fetch.reads(name)
        case .node(let pass): (pass.node.readsInput && pass.input == name) || pass.bindings.contains(name)
        }
    }

    /// Its `overlay` step, if any.
    public var overlay: DisplayStep.Overlay? {
        if case .fused(let pass) = self { pass.overlay } else { nil }
    }
}

/// The steps of a fused pass as fields in the order its kernel runs them, each run once or left out (`nil`, `false`):
/// no other order is representable, and `FlowGraph` keeps the values to the plan invariants
/// (docs/architecture/rendering.md#plan-invariants).
public struct FusedPass: Sendable, Equatable {
    /// What the pass reads, and how.
    public enum Fetch: Sendable, Equatable {
        /// Every plane of `DisplayPlan.Source`, hardware bilinear, to non-linear R'G'B'.
        case source(SourceSteps)
        /// As `source`, from textures nodes wrote in place of decoded planes at the plane hooks
        /// (docs/architecture/rendering.md#hook-points).
        // Indirect: a fetch of the decoded planes copies as cheaply as without it.
        indirect case sourceTextures(SourceSteps, planes: SourcePlanes)
        /// A texture, hardware bilinear (mpv `BIND`).
        case texture(DisplayTextureName)
        /// A texture through a sampler node (`NodeDescriptor.isSampler`).
        case sampler(node: DisplayStep.Node, input: DisplayTextureName)
        /// Planes merged without converting them, for nodes at `native` or `plane-scaled`, or to merge the two decoded
        /// chroma planes into one texture for nodes at `plane(chroma)` (docs/architecture/rendering.md#hook-points);
        /// no other step joins the pass.
        case planes(PlaneMerge)

        /// The texture it reads; `nil` for planes.
        public var input: DisplayTextureName? {
            switch self {
            case .source, .sourceTextures, .planes: nil
            case .texture(let name), .sampler(_, let name): name
            }
        }

        /// Whether `reads` has `name`; allocates nothing.
        public func reads(_ name: DisplayTextureName) -> Bool {
            switch self {
            case .texture(let input), .sampler(_, let input): input == name
            case .source: false
            case .sourceTextures(_, let planes): planes.names(name)
            case .planes(let merge):
                switch (merge.output, merge.planes) {
                case (.chroma, .separate(_, let chroma)): chroma == name
                default: merge.planes.names(name)
                }
            }
        }

        /// Every texture it reads, decoded planes included.
        public var reads: [DisplayTextureName] {
            switch self {
            case .source: []
            case .sourceTextures(_, let planes): planes.textures
            case .planes(let merge):
                switch (merge.output, merge.planes) {
                case (.chroma, .separate(_, let chroma)): chroma.map { [$0] } ?? []
                default: merge.planes.textures
                }
            case .texture(let name), .sampler(_, let name): [name]
            }
        }
    }

    /// Textures a fetch reads in place of the decoded planes, which nodes at the plane hooks wrote
    /// (docs/architecture/rendering.md#hook-points); they hold normalized code values.
    public enum SourcePlanes: Sendable, Equatable {
        /// Y' in `luma`, the decoded plane (`DisplayTextureName.plane(0)`) or a texture; Cb and Cr in the first two
        /// channels of `chroma`, or `nil` for the decoded chroma planes, if any.
        case separate(luma: DisplayTextureName, chroma: DisplayTextureName?)
        /// Y'CbCr at luma size, as `PlaneMerge.Output.native` writes it.
        case native(DisplayTextureName)

        /// Whether `textures` has `name`.
        public func names(_ name: DisplayTextureName) -> Bool {
            switch self {
            case .separate(let luma, let chroma): luma == name || chroma == name
            case .native(let native): native == name
            }
        }

        /// Every texture it names.
        public var textures: [DisplayTextureName] {
            switch self {
            case .separate(let luma, let chroma): chroma.map { [luma, $0] } ?? [luma]
            case .native(let name): [name]
            }
        }
    }

    /// Steps from the source's planes to the `main` hook.
    public struct SourceSteps: Sendable, Equatable {
        /// `nil` without chroma at a lower resolution than luma.
        public var chromaUpsample: DisplayStep.ChromaUpsample?
        public var yuvToRGB: DisplayStep.YUVToRGB
        public var colorAdjust: DisplayStep.ColorAdjust?

        public init(chromaUpsample: DisplayStep.ChromaUpsample?, yuvToRGB: DisplayStep.YUVToRGB, colorAdjust: DisplayStep.ColorAdjust? = nil) {
            self.chromaUpsample = chromaUpsample
            self.yuvToRGB = yuvToRGB
            self.colorAdjust = colorAdjust
        }
    }

    public var fetch: Fetch
    /// The fetch samples at output coordinates into `DisplayPlan.Geometry.destination`, applying mirror and rotation:
    /// hardware bilinear, or the sampler as its filter; else 1:1.
    public var scale: Bool
    /// Non-linear R'G'B' to display-linear light, before a `scale` node resamples in it (`render.scale-light`) or the
    /// graph tone maps.
    public var linearize: DisplayStep.Linearization?
    /// Linear light into a sigmoid curve, which keeps a scaler's ringing off dark edges.
    public var sigmoidize: DisplayStep.Sigmoid?
    /// Back from `sigmoidize`, at output size.
    public var unsigmoidize: DisplayStep.Sigmoid?
    /// Back from `linearize`, before the output steps.
    public var delinearize: DisplayStep.Linearization?
    /// The graph's tone mapping, in display-linear light.
    public var toneMap: DisplayStep.ToneMap?
    /// Display-linear light to the output's primaries and transfer function, after the graph tone maps.
    public var encode: DisplayStep.Encoding?
    public var overlay: DisplayStep.Overlay?
    /// Ordered dither into the target, for a drawable with less precision than the picture.
    public var dither: DisplayStep.Dither?
    public var output: PassOutput

    public init(
        fetch: Fetch,
        scale: Bool = false,
        linearize: DisplayStep.Linearization? = nil,
        sigmoidize: DisplayStep.Sigmoid? = nil,
        unsigmoidize: DisplayStep.Sigmoid? = nil,
        delinearize: DisplayStep.Linearization? = nil,
        toneMap: DisplayStep.ToneMap? = nil,
        encode: DisplayStep.Encoding? = nil,
        overlay: DisplayStep.Overlay? = nil,
        dither: DisplayStep.Dither? = nil,
        output: PassOutput
    ) {
        self.fetch = fetch
        self.scale = scale
        self.linearize = linearize
        self.sigmoidize = sigmoidize
        self.unsigmoidize = unsigmoidize
        self.delinearize = delinearize
        self.toneMap = toneMap
        self.encode = encode
        self.overlay = overlay
        self.dither = dither
        self.output = output
    }
}

/// The fetch of a pass that merges planes without converting them, 1:1 into what the pass writes.
public struct PlaneMerge: Sendable, Equatable {
    /// What the pass writes, as normalized code values.
    public enum Output: Sendable, Equatable {
        /// Y', Cb, Cr: `NATIVE`, at luma size.
        case native
        /// Cb, Cr in the first two channels: `CHROMA_SCALED`, at luma size, or `CHROMA`, at chroma size.
        case chroma
    }

    /// `FusedPass.SourcePlanes.separate`.
    public var planes: FusedPass.SourcePlanes
    /// Chroma to luma size; `nil` when chroma is at the size the pass writes.
    public var chromaUpsample: DisplayStep.ChromaUpsample?
    public var output: Output

    public init(planes: FusedPass.SourcePlanes, chromaUpsample: DisplayStep.ChromaUpsample?, output: Output) {
        self.planes = planes
        self.chromaUpsample = chromaUpsample
        self.output = output
    }
}

/// A module's node (docs/architecture/rendering.md#runtime-interface) reading one texture and writing its output.
public struct NodePass: Sendable, Equatable {
    public var node: DisplayStep.Node
    /// The picture at its hook; a decoded plane (`DisplayTextureName.plane(_:)`) at `plane`. Read only with
    /// `DisplayStep.Node.readsInput`; without it, its lifetime may have ended (`DisplayPlan.lifetime(of:)`).
    public var input: DisplayTextureName
    public var output: PassOutput
    /// `NodeDescriptor.bindings`, each resolved to the texture it names now (docs/architecture/rendering.md#texture-table).
    public var bindings: [DisplayTextureName]
    /// `NodeTextures.scratch`, alive only during this pass.
    public var scratch: [ScratchTexture]

    public init(
        node: DisplayStep.Node,
        input: DisplayTextureName,
        output: PassOutput,
        bindings: [DisplayTextureName] = [],
        scratch: [ScratchTexture] = []
    ) {
        self.node = node
        self.input = input
        self.output = output
        self.bindings = bindings
        self.scratch = scratch
    }
}

public enum PassOutput: Sendable, Equatable {
    /// The presenter's drawable.
    case target
    /// An entry of `DisplayPlan.textures` (mpv `SAVE`).
    case texture(DisplayTextureName)
}

/// Names a texture of `DisplayPlan.textures`: the hook it holds the picture at, in mpv's names, or a saved texture.
public struct DisplayTextureName: RawRepresentable, Sendable, Hashable, CustomStringConvertible {
    public var rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }

    /// Decoded plane `index` of the frame, which the runtime binds as decoded, its samples scaled to normalized code
    /// values; never in `textures`.
    public static func plane(_ index: Int) -> Self {
        Self("PLANE\(index)")
    }

    /// The index of a `plane(_:)` name; `nil` for others, `PLANE02` among them.
    public var decodedPlane: Int? {
        guard rawValue.hasPrefix("PLANE"), let index = Int(rawValue.dropFirst(5)), Self.plane(index) == self else { return nil }
        return index
    }

    /// Y' (`plane(luma)`).
    public static let luma = Self("LUMA")
    /// Cb and Cr (`plane(chroma)`).
    public static let chroma = Self("CHROMA")
    /// Cb and Cr at luma size (`plane-scaled(chroma)`).
    public static let chromaScaled = Self("CHROMA_SCALED")
    /// Planes merged at luma size, before Y'CbCr→R'G'B'.
    public static let native = Self("NATIVE")
    /// Non-linear R'G'B' in the source's transfer function.
    public static let main = Self("MAIN")
    /// Display-linear RGB (`DisplayStep.Linearization`).
    public static let linear = Self("LINEAR")
    /// Sigmoidized linear RGB (`DisplayStep.Sigmoid`).
    public static let sigmoid = Self("SIGMOID")
    /// Right before the scaler (`preKernel`), in its light.
    public static let preKernel = Self("PREKERNEL")
    /// Right after the scaler (`postKernel`), at output size.
    public static let postKernel = Self("POSTKERNEL")
    /// At output size.
    public static let scaled = Self("SCALED")
    /// Encoded for the output, before overlays; with `DisplayPlan.writesOutput` the kept one, so `textures` never
    /// takes this name.
    public static let output = Self("OUTPUT")
    /// With overlays blended.
    public static let overlay = Self("OVERLAY")
}

public struct DisplayTexture: Sendable, Equatable {
    public var name: DisplayTextureName
    public var size: PixelSize
    public var pixelFormat: TextureFormat
    /// Where its samples sit relative to the source's; the `scale` step that reads it compensates.
    public var transform: TextureTransform

    public init(name: DisplayTextureName, size: PixelSize, pixelFormat: TextureFormat, transform: TextureTransform = .identity) {
        self.name = name
        self.size = size
        self.pixelFormat = pixelFormat
        self.transform = transform
    }
}

/// Parameters of the Display Graph's steps (docs/architecture/rendering.md#built-in-steps), as `DisplayPass` holds them.
public enum DisplayStep {
    /// SDR white in cd/m² (BT.2408): display light 1, the peak HDR maps to in an SDR image, and overlay white on HDR
    /// outputs.
    public static let sdrWhite = 203.0

    /// A built-in step, by the name of its `FusedPass` field; `DisplayRuntime.supportedSteps` lists those a runtime runs
    /// (docs/architecture/rendering.md#runtime-interface).
    public enum Kind: Sendable, Hashable, CaseIterable {
        case chromaUpsample
        case yuvToRGB
        case colorAdjust
        case linearize
        case sigmoidize
        case scale
        case unsigmoidize
        case delinearize
        case toneMap
        case encode
        case overlay
        case dither
    }

    /// A module's node in the plan: a `NodePass`, or a sampler fetching a `FusedPass`.
    public struct Node: Sendable, Equatable {
        /// Into the `nodes` given to `DisplayConnection.makePipeline(_:nodes:states:)`.
        public var index: Int
        /// `NodeDescriptor.id` of that node.
        public var id: String
        /// `NodeDescriptor.isSampler` of that node.
        public var isSampler: Bool
        /// `NodeDescriptor.readsInput` of that node: without it, its `NodePass` does not read `NodePass.input`.
        public var readsInput: Bool

        public init(index: Int, id: String, isSampler: Bool = false, readsInput: Bool = true) {
            self.index = index
            self.id = id
            self.isSampler = isSampler
            self.readsInput = readsInput
        }
    }

    public struct ChromaUpsample: Sendable, Equatable {
        public var subsampling: ChromaSubsampling
        public var location: ChromaLocation

        public init(subsampling: ChromaSubsampling, location: ChromaLocation) {
            self.subsampling = subsampling
            self.location = location
        }

        /// How far chroma texel centers sit from where centered chroma's would, in chroma texels (libplacebo's chroma
        /// shift, with the opposite sign): a luma position maps to chroma at `position / factor + offset`.
        public var offset: SIMD2<Double> {
            let factor = SIMD2(Double(subsampling.horizontalFactor), Double(subsampling.verticalFactor))
            // Chroma texel i sits at luma s·i + 0.5 when co-sited, s·i + s/2 when centered: co-sited is 0.5 − 0.5/s texels off.
            let cosited = 0.5 - 0.5 / factor
            let horizontal = switch location {
            case .left, .topLeft, .bottomLeft, .unspecified: cosited.x
            case .center, .top, .bottom: 0.0
            }
            // H.273 locations are defined for 4:2:0 only; 4:2:2 keeps their horizontal part (factor.y = 1 zeroes the vertical one).
            let vertical = switch location {
            case .topLeft, .top: cosited.y
            case .bottomLeft, .bottom: -cosited.y
            case .left, .center, .unspecified: 0.0
            }
            return SIMD2(horizontal, vertical)
        }

        /// Where the chroma plane's samples sit relative to the source's (`TextureTransform`), for a plane of `size`.
        public func transform(chromaSize size: PixelSize) -> TextureTransform {
            TextureTransform(offset: -offset / SIMD2(Double(size.width), Double(size.height)))
        }
    }

    /// The `MatrixCoefficients` `yuvToRGB` can have, by the same names; `FlowGraph` approximates the rest
    /// (docs/architecture/rendering.md#built-in-steps).
    public enum YUVMatrix: String, Sendable, Hashable, CaseIterable {
        case smpte170m
        case bt709
        case bt2020NCL
        /// R'G'B' coded as G, B, R in the Y', Cb, Cr samples (H.273): no conversion, every component at luma's range.
        case identity
    }

    public struct YUVToRGB: Sendable, Equatable {
        public var matrix: YUVMatrix
        public var range: ColorRange
        public var bitDepth: Int

        public init(matrix: YUVMatrix, range: ColorRange, bitDepth: Int) {
            self.matrix = matrix
            self.range = range
            self.bitDepth = bitDepth
        }
    }
}

extension DisplayStep {
    /// The user's color adjustments (docs/architecture/rendering.md#built-in-steps), in mpv's order: saturation, contrast,
    /// brightness, gamma. PQ and HLG are adjusted in display light relative to SDR white, encoded with a 1/2.4 power.
    public struct ColorAdjust: Sendable, Equatable {
        /// The source's; selects the light the adjustments act in.
        public var transfer: TransferCharacteristics
        /// Chroma gain; 1 is neutral.
        public var saturation: Double
        /// Gain that keeps black; 1 is neutral.
        public var contrast: Double
        /// Offset; 0 is neutral.
        public var brightness: Double
        /// Output = max(input, 0)^(1 / gamma); 1 is neutral.
        public var gamma: Double

        public init(transfer: TransferCharacteristics, saturation: Double, contrast: Double, brightness: Double, gamma: Double) {
            self.transfer = transfer
            self.saturation = saturation
            self.contrast = contrast
            self.brightness = brightness
            self.gamma = gamma
        }

        /// Upper bound in cd/m² of PQ or HLG display light whose largest component is at most `peak`, after this
        /// adjustment; runtimes stay within it (docs/architecture/rendering.md#output-color). Saturation above 1 raises the
        /// largest component by at most its factor, and the other steps are monotonic.
        public func peak(after peak: Double) -> Double {
            let white = DisplayStep.sdrWhite
            let signal = pow(peak / white, 1 / 2.4) * max(saturation, 1)
            let offset = contrast * signal + brightness
            // The runtime treats values below 1e-6 as black before gamma.
            guard offset >= 1e-6 else { return 0 }
            return white * pow(pow(offset, 1 / gamma), 2.4)
        }
    }

    /// Tone mapping by the graph (docs/architecture/rendering.md#built-in-steps), for outputs the compositor does not tone map:
    /// the BT.2390 EETF on max(R, G, B), which keeps hue, maps `sourcePeak` to the target peak. Display-linear light in
    /// and out, 1 = SDR white (203 cd/m², BT.2408).
    public struct ToneMap: Sendable, Equatable {
        /// Brightest light of the picture, in cd/m².
        public var sourcePeak: Double
        /// In cd/m²; `nil` for the display's current headroom times SDR white, which the runtime takes from each
        /// `VSyncTiming.headroom` without recompiling.
        public var targetPeak: Double?

        public init(sourcePeak: Double, targetPeak: Double?) {
            self.sourcePeak = sourcePeak
            self.targetPeak = targetPeak
        }

        /// The EETF to `targetPeak` in cd/m².
        public func eetf(targetPeak: Double) -> DisplayStep.EETF {
            EETF(sourceSignal: PerceptualQuantizer.signal(nits: sourcePeak), targetPeak: targetPeak)
        }
    }

    /// BT.2390 EETF constants for `ToneMap`, in PQ signal. A target at or above the source leaves light as it is.
    public struct EETF: Sendable, Equatable {
        /// The source peak.
        public var sourceSignal: Double
        /// The target peak over the source peak (maxLum), at most 1.
        public var maxLuminance: Double
        /// Where the knee starts (KS).
        public var kneeStart: Double { 1.5 * maxLuminance - 0.5 }

        /// `sourceSignal` is `PerceptualQuantizer.signal(nits:)` of the source peak, so a runtime can keep it while the
        /// target changes.
        public init(sourceSignal: Double, targetPeak: Double) {
            self.sourceSignal = sourceSignal
            maxLuminance = min(PerceptualQuantizer.signal(nits: targetPeak) / sourceSignal, 1)
        }
    }

    /// The output's transfer function `encode` writes, by its `TransferCharacteristics` name.
    public enum EncodingCurve: String, Sendable, Hashable {
        case srgb
        /// Extended-range light as it is, for an extended-range drawable.
        case linear
    }

    /// Display-linear light, 1 = SDR white, to the output (docs/architecture/rendering.md#built-in-steps): converted from
    /// `sourcePrimaries` to `primaries` in linear light, then encoded with `curve`.
    public struct Encoding: Sendable, Equatable {
        /// The source's; has `ColorPrimaries.chromaticities`.
        public var sourcePrimaries: ColorPrimaries
        /// The output's; has `ColorPrimaries.chromaticities`.
        public var primaries: ColorPrimaries
        public var curve: EncodingCurve

        public init(sourcePrimaries: ColorPrimaries, primaries: ColorPrimaries, curve: EncodingCurve) {
            self.sourcePrimaries = sourcePrimaries
            self.primaries = primaries
            self.curve = curve
        }
    }
}

extension DisplayStep {
    /// Between the source's transfer function and display-linear light, 1 = SDR white (203 cd/m², BT.2408)
    /// (docs/architecture/rendering.md#built-in-steps): SDR as BT.1886 with zero black (a 2.4 power); PQ and HLG as for color
    /// adjustments, HLG with the 1000 cd/m² OOTF.
    public struct Linearization: Sendable, Equatable {
        /// The source's.
        public var transfer: TransferCharacteristics

        public init(transfer: TransferCharacteristics) {
            self.transfer = transfer
        }
    }

    /// mpv's sigmoidal contrast curve over linear light clamped to [0, 1]: `center − log(1 / (x · scale + offset) − 1)
    /// / slope`, with `offset` and `scale` mapping 0 and 1 to themselves.
    public struct Sigmoid: Sendable, Equatable {
        public var center: Double
        public var slope: Double

        public init(center: Double, slope: Double) {
            self.center = center
            self.slope = slope
        }

        /// mpv's `sigmoid-center` and `sigmoid-slope` defaults.
        public static let standard = Self(center: 0.75, slope: 6.5)

        /// `offset` and `scale` of the curve.
        public var normalization: (offset: Double, scale: Double) {
            let offset = 1 / (1 + exp(slope * center))
            return (offset, 1 / (1 + exp(slope * (center - 1))) - offset)
        }
    }
}

extension DisplayStep {
    /// Ordered dither (docs/architecture/rendering.md#built-in-steps): adds a fixed threshold pattern of under one step of
    /// `bitDepth` per channel before the drawable rounds, so gradients do not band.
    public struct Dither: Sendable, Equatable {
        /// Bits per channel of the drawable, e.g. 8 for `bgra8Unorm`, 10 for `rgb10a2Unorm`.
        public var bitDepth: Int

        public init(bitDepth: Int) {
            self.bitDepth = bitDepth
        }
    }

    /// How `overlay` encodes overlays, by the `TransferCharacteristics` names.
    public enum OverlayCurve: String, Sendable, Hashable {
        case srgb
        /// The output's PQ.
        case smpte2084
        /// The output's HLG.
        case aribStdB67
        /// Extended-range light, 1 = SDR white, for an extended-range output.
        case linear
    }

    /// Blends the `OverlayFrame` given to `DisplayPipeline.render`, if any, over the output
    /// (docs/architecture/rendering.md#built-in-steps). Overlays are sRGB: converted to `primaries` in linear light, then
    /// encoded with `curve`, as `encode` names its curves for the runtime.
    public struct Overlay: Sendable, Equatable {
        /// The output's; has `ColorPrimaries.chromaticities`.
        public var primaries: ColorPrimaries
        public var curve: OverlayCurve
        /// Luminance of overlay white on PQ, HLG, or linear outputs, in cd/m².
        public var hdrWhite: Double

        public init(primaries: ColorPrimaries, curve: OverlayCurve, hdrWhite: Double) {
            self.primaries = primaries
            self.curve = curve
            self.hdrWhite = hdrWhite
        }

        /// For `output`: its PQ, HLG, or extended linear, else the overlays' own sRGB curve.
        public init(output: OutputColor, hdrWhite: Double = DisplayStep.sdrWhite) {
            let curve: OverlayCurve = switch output.transfer {
            case .smpte2084: .smpte2084
            case .aribStdB67: .aribStdB67
            case .linear: .linear
            default: .srgb
            }
            self.init(primaries: output.primaries, curve: curve, hdrWhite: hdrWhite)
        }
    }
}
