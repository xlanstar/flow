public import FlowModuleAPI
public import Metal

/// A Frame Graph node `Metal4DisplayRuntime` runs in a segment (docs/architecture/modules.md#metal): one output frame
/// per input frame, of the same time, encoded as compute work.
public protocol Metal4FilterNode: FilterNode {
    /// Input layouts it reads, preferred first; the segment's first node's are what it takes.
    var pixelFormats: [VideoPixelFormat] { get }
    /// Background, may block, possibly concurrently; once per segment. Compiles its pipeline states on `device` and
    /// returns the spec of its output for `input`, whose layout is in `pixelFormats`: any size and layout, the same
    /// `frameRate`. Throw to skip the segment.
    func prepare(input: StreamSpec, device: any MTLDevice) throws -> StreamSpec
    /// Frame Graph task, once per frame, one frame at a time; must not block. Sets its own pipeline states and argument
    /// tables on `encoder` and dispatches, reading `pass.input` and writing every plane of `pass.output`; the runtime
    /// orders it after the node before, and its own dispatches that depend on each other need barriers of their own.
    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4FramePass)
    /// Buffers and textures of its own the GPU reads, made resident for each frame; `nil` if none.
    var residencySet: (any MTLResidencySet)? { get }
}

extension Metal4FilterNode {
    public var runtime: RuntimeID { Metal4DisplayRuntime.runtimeID }
    public var residencySet: (any MTLResidencySet)? { nil }
}

/// One frame of a `Metal4FilterNode`: the planes it reads and those it writes.
public struct Metal4FramePass {
    /// The segment's input frame, or the node before's output, of the spec its `prepare` got.
    public let input: Metal4FramePlanes
    /// Of the spec its `prepare` returned.
    public let output: Metal4FramePlanes
}

/// The plane textures of one picture: plane `i` of its `VideoPixelFormat`, of `MTLPixelFormat` `r8Unorm`, `rg8Unorm`,
/// `r16Unorm`, or `rg16Unorm` by its components and bytes per sample (samples as the layout stores them, e.g. `p010`'s
/// in the high bits).
public struct Metal4FramePlanes {
    let planes: SourceTextures

    public var pixelFormat: VideoPixelFormat { planes.format }
    public var count: Int { planes.count }

    /// `plane` below `count`.
    public subscript(plane: Int) -> any MTLTexture { planes[plane] }
}
