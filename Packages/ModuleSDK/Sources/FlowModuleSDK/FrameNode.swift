package import FlowModuleABI
public import Metal

// Frame Graph nodes (docs/architecture/rendering.md#frame-graph), as flow_module.h's FlowFrameNode carries them.

/// The graph a node type's entries run in, and the list users add them to.
public enum NodeGraph: Sendable, Hashable {
    /// `render.frame-nodes`: `FilterNode`s, before decoded frames are queued.
    case frame
    /// `render.display-nodes`: `ShaderNode`s, within their hook.
    case display
}

/// The frames of a stream, which a Frame Graph node reads or writes.
public struct StreamSpec: Sendable, Hashable {
    /// In stored orientation.
    public var size: PixelSize
    public var pixelFormat: VideoPixelFormat
    public var color: ColorInfo
    /// Nominal frames per second; `nil` if unknown or variable.
    public var frameRate: Rational?

    public init(size: PixelSize, pixelFormat: VideoPixelFormat, color: ColorInfo = ColorInfo(), frameRate: Rational? = nil) {
        self.size = size
        self.pixelFormat = pixelFormat
        self.color = color
        self.frameRate = frameRate
    }
}

/// A Frame Graph node: one output frame per input frame, of the same time, unless its runtime lets it raise the frame rate,
/// run by the runtime its protocol names. Only a node type of `NodeGraph.frame` makes them; Flow releases one on the main thread once the segment that ran it
/// is
/// released and the GPU finished its frames.
public protocol FilterNode: RenderNode {
    /// Starts with the module's id and a dot; names the node in Flow's statistics. Entries may share it.
    var id: String { get }
}

/// The input frames a `Metal4FilterNode` reads around the current one.
public struct FrameWindow: Sendable, Hashable {
    /// Largest `before` and `after`; Flow refuses a node above it.
    public static let maximum = Int(FLOW_FRAME_WINDOW_MAX)
    public var before: Int
    public var after: Int

    public init(before: Int = 0, after: Int = 0) {
        self.before = before
        self.after = after
    }

    /// Only the current frame.
    public static let single = Self()
}

/// A node Flow's Metal 4 runtime (`metal4`) runs in a Frame Graph segment, with Flow's own (capabilities `.frameNode`
/// and `.frameNodeMetal4`): the segment reads each frame in place, writes the last node's output into IOSurfaces of its
/// pool, and commits and waits for the GPU itself.
public protocol Metal4FilterNode: FilterNode {
    /// Layouts it reads, preferred first; the segment's first node's are what the decoder may output.
    var pixelFormats: [VideoPixelFormat] { get }
    /// The frames `encode` reads, constant; other than `.single`, the default, it needs the capability `.frameNodeWindow`.
    var window: FrameWindow { get }
    /// For interpolators: an output at an input frame's time, or with no next frame to go toward, is that input frame,
    /// which Flow returns without `encode`. Applies only if the output's spec is the input's but for `frameRate`. Constant,
    /// `false` by default; `true` needs the capability `.frameNodeWindow`.
    var passesInputFrames: Bool { get }
    /// Any thread but the main one, possibly concurrently; may block; once, as a node belongs to one segment. Compiles its
    /// pipeline states on `device` and returns the spec of its output for `input`, whose layout is in `pixelFormats`: any
    /// size, layout, and color. The `frameRate` must stay, but with `window.after` above 0 it may be higher than a known
    /// one of `input`: Flow then outputs at that rate. Throw to leave the segment out.
    func prepare(input: StreamSpec, device: any MTLDevice) throws -> StreamSpec
    /// Frame Graph task, at most once per output frame, in their order; must not block. Sets its own pipeline states and
    /// argument tables on `encoder` and dispatches, reading `pass.input` or `pass.frame(_:)` and writing every plane of
    /// `pass.output`, which depends only on `pass`: what the node keeps between calls is a cache by
    /// `Metal4WindowFrame.index`. Flow orders it after the node before, and its own dispatches that depend on each other
    /// need barriers of their own. The GPU has finished the previous call's work, so the node may write its own shared
    /// buffers and reuse its textures.
    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4FramePass)
    /// Frame Graph task, once per frame, after `prepare`; must not block: buffers and textures of its own the GPU reads,
    /// made resident for the frame; the same set until the node is released. `nil` if none.
    var residencySet: (any MTLResidencySet)? { get }
}

extension Metal4FilterNode {
    public var window: FrameWindow { .single }
    public var passesInputFrames: Bool { false }
    public var residencySet: (any MTLResidencySet)? { nil }
}

/// One output frame of a `Metal4FilterNode`; valid only during `encode`.
public struct Metal4FramePass {
    /// The segment's input frame, or the node before's output, of the spec its `prepare` got: the last one at or before the
    /// output's time, `frame(0).planes`.
    public let input: Metal4FramePlanes
    /// Of the spec its `prepare` returned.
    public let output: Metal4FramePlanes
    /// Where the output lies from `frame(0)` (0) to `frame(1)` (1), below 1; 0 without a frame rate change or a next frame.
    public let position: Double
    private let window: FrameWindow
    /// `nil` from a Flow without `.frameNodeWindow`.
    private let frames: UnsafePointer<UnsafePointer<FlowMetal4WindowFrame>?>?

    /// `window` is the node's.
    package init(_ pass: FlowMetal4FramePass, window: FrameWindow) {
        input = Metal4FramePlanes(pass.input, count: Int(pass.input_count))
        output = Metal4FramePlanes(pass.output, count: Int(pass.output_count))
        position = pass.position
        self.window = window
        frames = Int(pass.window_count) == window.count ? pass.window : nil
    }

    /// The input frame `offset` frames from the current one, in `-window.before...window.after`. Past the stream's start or
    /// end, a seek, or a gap: the nearest frame on this side, with that frame's `index`. A node of the window `.single` gets
    /// the index 0 for every frame from a Flow without `.frameNodeWindow`.
    public func frame(_ offset: Int) -> Metal4WindowFrame {
        precondition(offset >= -window.before && offset <= window.after, "frame outside the node's window")
        guard let frames else {
            precondition(offset == 0, "no window from Flow")
            return Metal4WindowFrame(planes: input, index: 0)
        }
        // swiftlint:disable:next force_unwrapping - Flow passes `window_count` frames.
        let frame = FlowMetal4WindowFrame(reading: frames[window.before + offset]!)
        return Metal4WindowFrame(planes: Metal4FramePlanes(frame.planes, count: Int(frame.plane_count)), index: frame.index)
    }
}

/// An input frame of `Metal4FramePass.frame(_:)`.
public struct Metal4WindowFrame {
    public let planes: Metal4FramePlanes
    /// Same index, same frame. Consecutive frames have consecutive ones; a number is skipped at a seek or a gap, and none
    /// returns within a segment. Textures are reused between frames, so never identify a frame by its texture.
    public let index: UInt64
}

/// The plane textures of one picture, read by index: plane `i` of its `VideoPixelFormat`, of `MTLPixelFormat`
/// `r8Unorm`, `rg8Unorm`, `r16Unorm`, or `rg16Unorm` by its components and bytes per sample (samples as the layout
/// stores them, e.g. `p010`'s in the high bits). Not a `Collection`, as `Metal4NodeBindings`.
public struct Metal4FramePlanes {
    private let list: UnsafePointer<(any MTLTexture)?>?
    public let count: Int

    package init(_ list: UnsafePointer<(any MTLTexture)?>?, count: Int) {
        self.list = list
        self.count = list == nil ? 0 : count
    }

    public subscript(plane: Int) -> any MTLTexture {
        precondition(plane >= 0 && plane < count, "plane index out of range")
        // swiftlint:disable:next force_unwrapping - Flow passes `count` textures.
        return list.unsafelyUnwrapped[plane]!
    }
}

/// A Frame Graph node as the FlowFrameNode Flow calls; `ctx` holds it until `destroy`.
class FilterNodeBridge {
    /// The node's, as Flow read it.
    let window: FrameWindow
    let host: ModuleHost

    init(window: FrameWindow, host: ModuleHost) {
        self.window = window
        self.host = host
    }

    func prepare(input: StreamSpec, device: any MTLDevice) throws -> StreamSpec { preconditionFailure("abstract") }
    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4FramePass) { preconditionFailure("abstract") }
    func residencySet() -> (any MTLResidencySet)? { preconditionFailure("abstract") }

    /// Passes `node`, a `Metal4FilterNode`, to Flow through `FlowNodeSink.add_frame_node`, which takes its id and copies
    /// it; on an error the module keeps it, so its bridge goes here.
    static func pass(
        _ node: any FilterNode,
        host: ModuleHost,
        to function: (FlowStr, UnsafePointer<FlowFrameNode>, UnsafeMutablePointer<FlowError>) -> Int32
    ) throws(ModuleError) {
        guard let filter = node as? any Metal4FilterNode else { throw ModuleError(.failed, "\(node.id) is not a Metal4FilterNode") }
        let window = filter.window
        let passesInputFrames = filter.passesInputFrames
        // A Flow without it ignores both and would run the node without its window.
        if window != .single || passesInputFrames, !host.capabilities.contains(.frameNodeWindow) {
            throw ModuleError(.incompatible, "Flow lacks \(Capability.frameNodeWindow.rawValue)")
        }
        guard window.isValid else { throw ModuleError(.failed, window.problem(of: node.id)) }
        let arena = ABIArena()
        defer { withExtendedLifetime(arena) {} }
        var interface = metal4
        let formats = filter.pixelFormats.map(\.rawValue)
        interface.pixel_formats = arena.copy(formats)
        interface.pixel_format_count = UInt32(formats.count)
        interface.frames_before = UInt32(window.before)
        interface.frames_after = UInt32(window.after)
        interface.passes_input_frames = passesInputFrames ? 1 : 0
        var flow = FlowFrameNode.empty()
        flow.ctx = Unmanaged.passRetained(bridge(filter, window: window, host: host)).toOpaque()
        flow.runtime = arena.str(FLOW_RUNTIME_METAL4)
        flow.runtime_interface = UnsafeRawPointer(arena.copy(interface))
        flow.destroy = releaseContext
        let id = arena.str(node.id)
        do {
            try host.check { function(id, &flow, $0) }
        } catch {
            flow.destroy?(flow.ctx)
            throw error
        }
    }

    private static func bridge(_ node: some Metal4FilterNode, window: FrameWindow, host: ModuleHost) -> FilterNodeBridge {
        Metal4FilterNodeBridge(node, window: window, host: host)
    }

    /// FlowFrameNode.runtime_interface of every node but its `pixel_formats` and window, which Flow copies when the node is
    /// added.
    static var metal4: FlowMetal4FilterNode {
        var flow = FlowMetal4FilterNode.empty()
        flow.prepare = { ctx, input, device, output, failure in
            let bridge = contextObject(ctx, as: FilterNodeBridge.self)
            do {
                guard let input, let device, let output else { throw ModuleError(.failed, "no input, device, or output") }
                let spec = try bridge.prepare(input: StreamSpec(FlowStreamSpec(reading: input)), device: device)
                var flow = FlowStreamSpec(reading: output)
                spec.write(to: &flow)
                flow.write(to: output)
                return FLOW_OK
            } catch {
                return bridge.host.fail(failure, error)
            }
        }
        flow.encode = { ctx, encoder, pass in
            guard let encoder, let pass else { return }
            let bridge = contextObject(ctx, as: FilterNodeBridge.self)
            bridge.encode(encoder, pass: Metal4FramePass(FlowMetal4FramePass(reading: pass), window: bridge.window))
        }
        flow.residency_set = { ctx in contextObject(ctx, as: FilterNodeBridge.self).residencySet() }
        return flow
    }
}

private final class Metal4FilterNodeBridge<Node: Metal4FilterNode>: FilterNodeBridge {
    let typed: Node

    init(_ node: Node, window: FrameWindow, host: ModuleHost) {
        typed = node
        super.init(window: window, host: host)
    }

    override func prepare(input: StreamSpec, device: any MTLDevice) throws -> StreamSpec {
        try typed.prepare(input: input, device: device)
    }

    override func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4FramePass) { typed.encode(encoder, pass: pass) }
    override func residencySet() -> (any MTLResidencySet)? { typed.residencySet }
}

// MARK: ABI

extension FlowStreamSpec: ABIStruct {}
extension FlowFrameNode: ABIStruct {}
extension FlowFrameNode: ModuleVTable {}
extension FlowMetal4WindowFrame: ABIStruct {}
extension FlowMetal4FramePass: ABIStruct {}
extension FlowMetal4FilterNode: ABIStruct {}

extension FrameWindow {
    /// The frames of FlowMetal4FramePass.window.
    package var count: Int { before + 1 + after }

    package var isValid: Bool {
        (0...Self.maximum).contains(before) && (0...Self.maximum).contains(after)
    }

    /// Why Flow refuses the node `id` unless `isValid`, as Flow words it.
    package func problem(of id: String) -> String {
        "\(id) reads more than \(Self.maximum) frames before or after"
    }
}

extension StreamSpec {
    package init(_ spec: FlowStreamSpec) {
        let rate = spec.frame_rate_numerator > 0 && spec.frame_rate_denominator > 0
        self.init(
            size: PixelSize(width: Int(spec.width), height: Int(spec.height)),
            pixelFormat: VideoPixelFormat(rawValue: spec.pixel_format),
            color: ColorInfo(
                primaries: spec.color_primaries, transfer: spec.color_transfer, matrix: spec.color_matrix,
                range: spec.color_range, chromaLocation: spec.chroma_location
            ),
            frameRate: rate ? Rational(spec.frame_rate_numerator, spec.frame_rate_denominator) : nil
        )
    }

    /// Its fields in `spec`, whose other fields stay.
    package func write(to spec: inout FlowStreamSpec) {
        spec.width = Int32(clamping: size.width)
        spec.height = Int32(clamping: size.height)
        spec.pixel_format = pixelFormat.rawValue
        spec.frame_rate_numerator = frameRate?.numerator ?? 0
        spec.frame_rate_denominator = frameRate?.denominator ?? 0
        spec.color_primaries = color.primaries
        spec.color_transfer = color.transfer
        spec.color_matrix = color.matrix
        spec.color_range = color.abiRange
        spec.chroma_location = color.abiChromaLocation
    }
}
