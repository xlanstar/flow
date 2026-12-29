public import FlowMedia
public import FlowPlayerAPI

/// A module's image processing step (docs/architecture/rendering.md#runtime-interface).
public protocol RenderNode: AnyObject, Sendable {
    /// What it is and where it runs; constant.
    var descriptor: NodeDescriptor { get }
    /// The runtime that runs it.
    var runtime: RuntimeID { get }
    /// Quality level to run at, 0 the highest, below `descriptor.qualityLevels`; levels keep the `NodeSpec`, so the
    /// runtime calls it between two frames without recompiling.
    func setQuality(_ level: Int)
}

/// A Display Graph node that runs GPU work its runtime encodes synchronously, without blocking; its runtime casts it to
/// its own node protocol. Runs alone in its pass, unless a sampler (`NodeDescriptor.isSampler`).
public protocol ShaderNode: RenderNode {
    /// Control plane, whenever the graph compiles. The output for `input`, the scratch textures its pass uses, which
    /// `FlowGraph` plans textures from, and the node's state for this plan, which its runtime gives each `encode`.
    /// Throw to leave the node out of this plan.
    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures
}

/// A Frame Graph node that may run asynchronously, on the CPU or an external runtime; placed only `.frame`. The segment
/// its `FrameRuntime` makes decides its output and the frames it needs.
public protocol FilterNode: RenderNode {}

/// A plane of the decoded picture, by the kind of samples it holds (mpv `LUMA`, `CHROMA`, `ALPHA`, `RGB`, `XYZ`).
public enum VideoPlane: String, Sendable, Hashable, Comparable, CaseIterable {
    case luma
    /// Cb and Cr in one texture, merged when the frame stores them in two planes.
    case chroma
    case alpha
    case rgb
    case xyz

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.order < rhs.order
    }

    private var order: Int {
        switch self {
        case .luma: 0
        case .chroma: 1
        case .alpha: 2
        case .rgb: 3
        case .xyz: 4
        }
    }
}

/// Positions in the Display Graph, in order (docs/architecture/rendering.md#hook-points); mpv's order and names.
public enum Hook: Sendable, Hashable, Comparable, CustomStringConvertible {
    /// One decoded plane (docs/architecture/rendering.md#hook-points).
    case plane(VideoPlane)
    /// One plane at luma size, after chroma upsampling: only `.chroma` and `.alpha`.
    case planeScaled(VideoPlane)
    case native
    case main
    case linear
    case sigmoid
    /// mpv `PREKERNEL`: right before the scaler, in its light.
    case preKernel
    case scale
    /// mpv `POSTKERNEL`: right after the scaler, at the output size and still in its light.
    case postKernel
    case scaled
    case tonemap
    case output
    case overlay
    case dither

    /// At most one node runs here, in place of the runtime's fallback.
    public var isExclusive: Bool {
        self == .scale || self == .tonemap || self == .dither
    }

    /// Every hook in order, each plane hook for every plane.
    public static let allCases: [Self] = VideoPlane.allCases.map(Self.plane) + VideoPlane.allCases.map(Self.planeScaled) + [
        .native, .main, .linear, .sigmoid, .preKernel, .scale, .postKernel, .scaled, .tonemap, .output, .overlay, .dither,
    ]

    public static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.order, lhs.plane ?? .luma) < (rhs.order, rhs.plane ?? .luma)
    }

    /// Its name in logs and statistics: `plane(luma)`, `plane-scaled(chroma)`, `main`.
    public var description: String {
        switch self {
        case .plane(let plane): "plane(\(plane.rawValue))"
        case .planeScaled(let plane): "plane-scaled(\(plane.rawValue))"
        case .native: "native"
        case .main: "main"
        case .linear: "linear"
        case .sigmoid: "sigmoid"
        case .preKernel: "pre-kernel"
        case .scale: "scale"
        case .postKernel: "post-kernel"
        case .scaled: "scaled"
        case .tonemap: "tonemap"
        case .output: "output"
        case .overlay: "overlay"
        case .dither: "dither"
        }
    }

    /// The plane of `plane` and `planeScaled`.
    public var plane: VideoPlane? {
        switch self {
        case .plane(let plane), .planeScaled(let plane): plane
        default: nil
        }
    }

    private var order: Int {
        switch self {
        case .plane: 0
        case .planeScaled: 1
        case .native: 2
        case .main: 3
        case .linear: 4
        case .sigmoid: 5
        case .preKernel: 6
        case .scale: 7
        case .postKernel: 8
        case .scaled: 9
        case .tonemap: 10
        case .output: 11
        case .overlay: 12
        case .dither: 13
        }
    }
}

/// Where a node runs.
public enum NodePlacement: Sendable, Equatable {
    /// In the Frame Graph, in the user's order; its runtime is a `FrameRuntime`.
    case frame
    /// In the Display Graph, at the hook.
    case display(Hook)
}

/// The color space a node works in.
public enum NodeColorSpace: Sendable, Hashable {
    /// Y'CbCr code values, normalized.
    case yCbCr
    /// R'G'B' in a transfer function: the source's before `tonemap`, the output's from `output` on.
    case nonlinearRGB
    /// Display-linear RGB, 1 = SDR white.
    case linearRGB
}

public struct NodeDescriptor: Sendable, Equatable {
    /// Unique among a module's nodes, e.g. `"sharpen"`; names the node in logs and plans.
    public var id: String
    public var placement: NodePlacement
    /// Each output pixel depends only on the same input pixel, at the same size (docs/architecture/rendering.md#pass-splitting).
    public var isPointwise: Bool
    /// Runs as the fetch of a pass of the runtime's steps, sampling its input where the pass asks, instead of alone in a
    /// pass: the steps after it join that pass (docs/architecture/rendering.md#pass-splitting). At `scale`, the `scale` step's
    /// filter.
    public var isSampler: Bool
    /// Reads its input; `false` for a node that reads only `bindings` (mpv's pass that binds neither `HOOKED` nor its
    /// hook), whose input then counts as no read, so its texture may be freed before the node runs
    /// (docs/architecture/rendering.md#texture-table). A sampler reads it whatever this says.
    public var readsInput: Bool
    /// The color space it needs; `nil` takes whatever its hook has. A hook in another space leaves the node out.
    public var colorSpace: NodeColorSpace?
    /// Number of quality levels (`RenderNode.setQuality`).
    public var qualityLevels: Int
    /// Names of the properties `configure` reads from `NodeContext.properties`, e.g. a strength the module registers;
    /// the graph recompiles when one changes.
    public var properties: [String]
    /// Textures it reads besides its input (mpv `BIND`): a hook's, by `DisplayTextureName`, or one an earlier node saved
    /// (`savedTexture`); the plan leaves the node out when one is not available
    /// (docs/architecture/rendering.md#texture-table). Not for a sampler.
    public var bindings: [DisplayTextureName]
    /// Writes its output under this name for later nodes to bind (mpv `SAVE`), leaving the picture at its hook as it
    /// was; `nil` replaces it. Not for a sampler.
    public var savedTexture: DisplayTextureName?

    public init(
        id: String,
        placement: NodePlacement,
        isPointwise: Bool = false,
        isSampler: Bool = false,
        readsInput: Bool = true,
        colorSpace: NodeColorSpace? = nil,
        qualityLevels: Int = 1,
        properties: [String] = [],
        bindings: [DisplayTextureName] = [],
        savedTexture: DisplayTextureName? = nil
    ) {
        self.id = id
        self.placement = placement
        self.isPointwise = isPointwise
        self.isSampler = isSampler
        self.readsInput = readsInput
        self.colorSpace = colorSpace
        self.qualityLevels = qualityLevels
        self.properties = properties
        self.bindings = bindings
        self.savedTexture = savedTexture
    }
}

/// Format of a texture between Display Graph steps, or of a node's own; a drawable's is a `DisplayPixelFormat`. Metal
/// reads a channel the format lacks as 0, and a missing alpha as 1.
public enum TextureFormat: String, Sendable, Hashable, CaseIterable {
    case r16Float
    case rg16Float
    case rgba16Float
    case r32Float
    case rg32Float
    case rgba32Float

    public var channelCount: Int {
        switch self {
        case .r16Float, .r32Float: 1
        case .rg16Float, .rg32Float: 2
        case .rgba16Float, .rgba32Float: 4
        }
    }

    public var bytesPerPixel: Int {
        switch self {
        case .r16Float: 2
        case .rg16Float, .r32Float: 4
        case .rgba16Float, .rg32Float: 8
        case .rgba32Float: 16
        }
    }
}

/// A picture between Display Graph steps.
public struct TextureSpec: Sendable, Equatable {
    public var size: PixelSize
    /// As a node reads a decoded plane too: one channel for luma, two for chroma, at shader precision.
    public var pixelFormat: TextureFormat

    public init(size: PixelSize, pixelFormat: TextureFormat) {
        self.size = size
        self.pixelFormat = pixelFormat
    }
}

/// Where a picture's samples sit relative to the source's (mpv `NAME_off`); the scaler compensates
/// (docs/architecture/rendering.md#runtime-interface).
public struct TextureTransform: Sendable, Equatable {
    /// Texture coordinate `t` shows the source at `t + offset`, both normalized to the picture; mpv's is in texels.
    public var offset: SIMD2<Double>

    public init(offset: SIMD2<Double> = .zero) {
        self.offset = offset
    }

    public static let identity = Self()
}

/// A node's input or output (docs/architecture/rendering.md#runtime-interface).
public struct NodeSpec: Sendable, Equatable {
    public var texture: TextureSpec
    public var transform: TextureTransform

    public init(texture: TextureSpec, transform: TextureTransform = .identity) {
        self.texture = texture
        self.transform = transform
    }
}

/// What a node's pass writes, and what it reads for one plan (`ShaderNode.configure`).
public struct NodeTextures: Sendable, Equatable {
    /// Its format holds every channel of the picture at the hook, or the plan leaves the node out: `r16Float` is enough
    /// for luma, `rg16Float` for chroma. A saved texture (`NodeDescriptor.savedTexture`) takes any.
    public var output: NodeSpec
    /// Textures of the node's own within its pass, e.g. between its dispatches; none for a sampler.
    public var scratch: [ScratchTexture]
    /// What `encode` reads in this plan, e.g. values from `NodeContext`; `nil` for none. The runtime gives it to every
    /// `encode` of the pipeline it builds for the plan and releases it once the GPU finished that pipeline's frames, so
    /// the pipeline of another plan never reads it (docs/architecture/rendering.md#hook-points).
    public var state: (any NodeState)?

    public init(output: NodeSpec, scratch: [ScratchTexture] = [], state: (any NodeState)? = nil) {
        self.output = output
        self.scratch = scratch
        self.state = state
    }

    /// The same state by identity.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.output == rhs.output && lhs.scratch == rhs.scratch && lhs.state === rhs.state
    }
}

/// A node's state for one plan (`NodeTextures.state`); an object, so `encode` reads it without copying.
public typealias NodeState = AnyObject & Sendable

/// A texture the runtime makes for a node's pass alone (docs/architecture/rendering.md#texture-table): its memory may hold other
/// textures outside the pass, so its contents are undefined when the pass starts.
public struct ScratchTexture: Sendable, Equatable {
    public var size: PixelSize
    public var format: TextureFormat

    public init(size: PixelSize, format: TextureFormat) {
        self.size = size
        self.format = format
    }
}

/// What `ShaderNode.configure` knows besides its input.
public struct NodeContext: Sendable, Equatable {
    /// Where the node runs.
    public var hook: Hook
    /// Size of `NATIVE`, without binding it, which would merge the planes into a texture each frame: that of the
    /// picture the Display Graph gets, which a Frame Graph node may have resized, unless a node before this one at
    /// `plane(luma)` or `native` resized it. At a plane hook, luma's size so far. The size before those nodes is each
    /// frame's `FlowFrameInfo.size`.
    public var nativeSize: PixelSize
    /// The video's size in the output, in the stored picture's orientation: what a `scale` node resamples to; rotation
    /// and placement follow it.
    public var scaledSize: PixelSize
    /// Values of `NodeDescriptor.properties` when the graph compiles; a property not registered is missing.
    public var properties: [String: PropertyValue]
    /// At `tonemap`: the brightest light of the picture in cd/m² (docs/architecture/rendering.md#built-in-steps), which the node
    /// maps to the target peak; `nil` at other hooks.
    public var sourcePeak: Double?
    /// At `tonemap`: the target peak in cd/m²; `nil` for the display's current headroom times SDR white, given each frame
    /// by the runtime (e.g. `Metal4NodePass.headroom`).
    public var targetPeak: Double?
    /// The textures of `NodeDescriptor.bindings`, by name.
    public var bindings: [DisplayTextureName: NodeSpec]
    /// The arguments of the instance its `NodeType` made it for, as `make` or `update` got them; empty for a node a
    /// module registers itself.
    public var arguments: [String: PropertyValue]

    public init(
        hook: Hook,
        nativeSize: PixelSize,
        scaledSize: PixelSize,
        properties: [String: PropertyValue] = [:],
        sourcePeak: Double? = nil,
        targetPeak: Double? = nil,
        bindings: [DisplayTextureName: NodeSpec] = [:],
        arguments: [String: PropertyValue] = [:]
    ) {
        self.hook = hook
        self.nativeSize = nativeSize
        self.scaledSize = scaledSize
        self.properties = properties
        self.sourcePeak = sourcePeak
        self.targetPeak = targetPeak
        self.bindings = bindings
        self.arguments = arguments
    }
}
