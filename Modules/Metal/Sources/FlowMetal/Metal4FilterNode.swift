public import FlowModuleAPI
public import Metal

/// The input frames a `Metal4FilterNode` reads around the current one.
public struct FrameWindow: Sendable, Hashable {
    /// Largest `before` and `after`; a segment with a node above it is skipped.
    public static let maximum = 4
    /// Only the current frame.
    public static let single = Self()

    public var before: Int
    public var after: Int

    public init(before: Int = 0, after: Int = 0) {
        self.before = before
        self.after = after
    }
}

/// A Frame Graph node `Metal4DisplayRuntime` runs in a segment (docs/architecture/modules.md#metal), encoded as compute
/// work: one output frame per input frame, of the same time, or frames at a higher rate.
public protocol Metal4FilterNode: FilterNode {
    /// Input layouts it reads, preferred first; the segment's first node's are what it takes.
    var pixelFormats: [VideoPixelFormat] { get }
    /// The input frames it reads for an output. Constant, read before `prepare`. `.single` by default.
    var window: FrameWindow { get }
    /// An output at an input frame's time, or with no next frame to go toward, is that input frame: the segment does
    /// not call `encode` for it. For interpolators; applies only if the output's spec is the input's but for
    /// `frameRate`. Constant; `false` by default.
    var passesInputFrames: Bool { get }
    /// Background, may block, possibly concurrently; once per node, which belongs to one segment. Compiles its pipeline
    /// states on `device` and returns the spec of its output for `input`, whose layout is in `pixelFormats`: any size
    /// and layout. A `frameRate` above the input's makes the segment output at that rate, which needs `window.after`
    /// above 0; a lower one, or another than an unknown one (`nil`), fails. Throw to skip the segment.
    func prepare(input: StreamSpec, device: any MTLDevice) throws -> StreamSpec
    /// Frame Graph task, at most once per output, in output order; must not block. Sets its own pipeline states and
    /// argument tables on `encoder` and dispatches, reading `pass`'s input and writing every plane of `pass.output`; the
    /// runtime orders it after the node before, and its own dispatches that depend on each other need barriers of their
    /// own.
    ///
    /// The GPU has finished the `encode` before, so the node may write its own shared buffers and reuse its textures.
    /// The output depends only on `pass`: what the node keeps between calls is a cache by `Metal4WindowFrame.index`.
    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4FramePass)
    /// Buffers and textures of its own the GPU reads, made resident for each frame; `nil` if none.
    var residencySet: (any MTLResidencySet)? { get }
}

extension Metal4FilterNode {
    public var runtime: RuntimeID { Metal4DisplayRuntime.runtimeID }
    public var window: FrameWindow { .single }
    public var passesInputFrames: Bool { false }
    public var residencySet: (any MTLResidencySet)? { nil }
}

/// One output of a `Metal4FilterNode`: the frames it reads and the planes it writes.
public struct Metal4FramePass {
    /// `frame(0)`'s: the last input frame at or before the output's time, or the node before's output, of the spec its
    /// `prepare` got.
    public var input: Metal4FramePlanes { frame(0).planes }
    /// Of the spec its `prepare` returned.
    public let output: Metal4FramePlanes
    /// Where the output lies from the current frame (0) to the next (1), below 1; 0 without a rate change or a next
    /// frame.
    public let position: Double
    /// The node's window, in time order.
    private let frames: [Metal4WindowFrame]
    private let current: Int

    /// `frames`: a node's window, whose frame `current` is the current one.
    init(frames: [Metal4WindowFrame], current: Int, output: Metal4FramePlanes, position: Double = 0) {
        self.frames = frames
        self.current = current
        self.output = output
        self.position = position
    }

    /// Only the current frame, for a node without a window.
    init(input: Metal4FramePlanes, index: UInt64 = 0, output: Metal4FramePlanes) {
        self.init(frames: [Metal4WindowFrame(planes: input, index: index)], current: 0, output: output)
    }

    /// The frame `offset` from the current one, in `-window.before...window.after`. Past the stream's start or end, a
    /// seek, or a gap: the nearest frame on this side, with that frame's `index`.
    public func frame(_ offset: Int) -> Metal4WindowFrame {
        frames[current + offset]
    }
}

/// An input frame of a `Metal4FramePass`.
public struct Metal4WindowFrame {
    public let planes: Metal4FramePlanes
    /// Same index, same frame. Consecutive frames have consecutive ones; a number is skipped at a seek or a gap, and none
    /// returns within a segment. Textures are reused between frames, so never identify a frame by its texture.
    public let index: UInt64
}

/// The plane textures of one picture: plane `i` of its `VideoPixelFormat`, of `MTLPixelFormat` `r8Unorm`, `rg8Unorm`,
/// `r16Unorm`, or `rg16Unorm` by its components and bytes per sample (samples as the layout stores them, e.g. `p010`'s
/// in the high bits).
public struct Metal4FramePlanes {
    let planes: SourceTextures

    public var count: Int { planes.count }

    /// `plane` below `count`.
    public subscript(plane: Int) -> any MTLTexture { planes[plane] }
}
