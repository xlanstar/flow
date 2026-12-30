public import CoreVideo
import Darwin
import FlowModuleABI
public import FlowModuleSDK
import Foundation
public import Metal

/// A `FlowFrameNode` of runtime `metal4` a node type of the Frame Graph made, read as Flow reads it; `run` and
/// `makeSegment` encode it as Flow's segment does. Its `destroy` runs on the main thread, as in Flow.
public final class TestFilterNode: @unchecked Sendable {
    // @unchecked Sendable: immutable; the ABI lets the node's functions run on the threads it names.
    public let id: String
    /// What Flow read from `pixel_formats`: the layouts it knows, in order.
    public let pixelFormats: [VideoPixelFormat]
    /// What Flow read from `frames_before` and `frames_after`.
    public let window: FrameWindow
    /// Flow returns the input frame, without `encode`, for an output at its time, if only the frame rate changes.
    public let passesInputFrames: Bool
    fileprivate let node: ModuleObject<FlowFrameNode>
    fileprivate let filter: FlowMetal4FilterNode
    /// Both sides list `.frameNodeWindow`.
    fileprivate let usesWindow: Bool

    /// Reads `vtable`'s runtime interface, valid only during `make`. `metal4Refusal` and `windowRefusal` are why
    /// `frame.node.metal4` and `frame.node.window` cannot be used, if they cannot; `maker`, the type, is released after the
    /// node's `destroy`.
    init(
        id: String,
        vtable: FlowFrameNode,
        metal4Refusal: ModuleError?,
        windowRefusal: ModuleError?,
        lifetime: ModuleLifetime,
        maker: AnyObject
    ) throws(ModuleError) {
        let runtime = vtable.runtime.string
        guard runtime == FLOW_RUNTIME_METAL4 else { throw ModuleError(.incompatible, "runtime \(runtime) is unknown") }
        if let metal4Refusal { throw metal4Refusal }
        guard let interface = vtable.runtime_interface else { throw ModuleError(.failed, "FlowFrameNode.runtime_interface is NULL") }
        let filter = FlowMetal4FilterNode(reading: interface.assumingMemoryBound(to: FlowMetal4FilterNode.self))
        try require([("prepare", filter.prepare != nil), ("encode", filter.encode != nil)], in: "FlowMetal4FilterNode")
        let codes = filter.pixel_formats.map { Array(UnsafeBufferPointer(start: $0, count: Int(filter.pixel_format_count))) } ?? []
        let pixelFormats = codes.map(VideoPixelFormat.init(rawValue:)).filter { $0.planes != nil }
        guard !pixelFormats.isEmpty else { throw ModuleError(.failed, "FlowMetal4FilterNode.pixel_formats has no layout Flow knows") }
        let window = FrameWindow(before: Int(filter.frames_before), after: Int(filter.frames_after))
        let passesInputFrames = filter.passes_input_frames != 0
        if window != .single || passesInputFrames, let windowRefusal { throw windowRefusal }
        guard window.isValid else { throw ModuleError(.failed, window.problem(of: id)) }
        self.id = id
        self.pixelFormats = pixelFormats
        self.window = window
        self.passesInputFrames = passesInputFrames
        usesWindow = windowRefusal == nil
        self.filter = filter
        node = ModuleObject(vtable, lifetime: lifetime, maker: maker)
    }

    deinit {
        guard pthread_main_np() == 0 else { return }
        let node = node
        DispatchQueue.main.async { withExtendedLifetime(node) {} }
    }

    /// As Flow's segment does once: `output` starts as `input`; throws, as the segment, for a layout the node does not
    /// read, or a changed frame rate, unless a node that reads the next frame raises a known one.
    public func prepare(input: StreamSpec, device: any MTLDevice) throws(ModuleError) -> StreamSpec {
        guard pixelFormats.contains(input.pixelFormat) else { throw ModuleError(.failed, "\(id) does not read \(input.pixelFormat.rawValue)") }
        var flowInput = FlowStreamSpec.empty()
        input.write(to: &flowInput)
        var output = flowInput
        let ctx = node.vtable.ctx
        try checked { filter.prepare?(ctx, &flowInput, device, &output, $0) ?? FLOW_ERROR_FAILED }
        let spec = StreamSpec(output)
        if spec.frameRate != input.frameRate {
            guard let rate = input.frameRate, let raised = spec.frameRate else {
                throw ModuleError(.failed, "\(id) changes the frame rate from or to an unknown one")
            }
            guard raised.isGreater(than: rate) else { throw ModuleError(.failed, "\(id) lowers the frame rate") }
            guard window.after > 0 else { throw ModuleError(.failed, "\(id) raises the frame rate but does not read the next frame") }
        }
        guard spec.size.width > 0, spec.size.height > 0, spec.pixelFormat.planes != nil else {
            throw ModuleError(.failed, "output \(spec.size.width) × \(spec.size.height) of layout \(spec.pixelFormat.rawValue)")
        }
        return spec
    }

    /// The node's own resources, after `prepare`.
    public var residencySet: (any MTLResidencySet)? {
        filter.residency_set?(node.vtable.ctx)
    }

    /// Runs the node once on the GPU, as Flow's segment does for a frame: `prepare` on the system's default device for
    /// `input`, an IOSurface-backed buffer of a layout in `pixelFormats`, of `color` and `frameRate`, then `encode` from
    /// its planes into those of a new IOSurface-backed buffer of the output's spec, which it returns once the GPU
    /// finished. A node with a `window` gets `input` for each of its frames; for different ones use `makeSegment`. Throws
    /// `.incompatible` without Metal 4.
    public func run(_ input: CVPixelBuffer, color: ColorInfo = ColorInfo(), frameRate: Rational? = nil) throws(ModuleError) -> CVPixelBuffer {
        try makeSegment(input: input, color: color, frameRate: frameRate).repeating(input, runs: 1).output
    }

    /// GPU time of each of `frames` frames of the node, for a benchmark: what `run` runs, as `TestDisplayNode.gpuTimes`.
    /// The frames have one index, so a node that caches by it does that work only in the first: time those of
    /// `TestFilterSegment.encode` instead.
    public func gpuTimes(
        _ input: CVPixelBuffer,
        color: ColorInfo = ColorInfo(),
        frameRate: Rational? = nil,
        frames: Int
    ) throws(ModuleError) -> [Duration] {
        try makeSegment(input: input, color: color, frameRate: frameRate).repeating(input, runs: frames).times
    }

    /// One segment of Flow's that runs only this node: `prepare` on the system's default device for a stream of frames like
    /// `input`, an IOSurface-backed buffer of a layout in `pixelFormats`, of `color` and `frameRate`. Make one per node, as
    /// a node belongs to one segment. Throws `.incompatible` without Metal 4.
    public func makeSegment(
        input: CVPixelBuffer,
        color: ColorInfo = ColorInfo(),
        frameRate: Rational? = nil
    ) throws(ModuleError) -> TestFilterSegment {
        guard let device = MTLCreateSystemDefaultDevice(), device.supportsFamily(.metal4) else { throw ModuleError(.incompatible, "no Metal 4 GPU") }
        let type = CVPixelBufferGetPixelFormatType(input)
        guard let format = pixelFormats.first(where: { $0.rawValue == type || $0.fullRangeType == type }) else {
            throw ModuleError(.failed, "\(id) does not read \(type)")
        }
        let size = PixelSize(width: CVPixelBufferGetWidth(input), height: CVPixelBufferGetHeight(input))
        let spec = StreamSpec(size: size, pixelFormat: format, color: color, frameRate: frameRate)
        return try TestFilterSegment(node: self, input: spec, output: prepare(input: spec, device: device), device: device)
    }
}

/// A `TestFilterNode` prepared once, then run for any number of outputs, for a node that keeps state between frames. Each
/// `encode` gets the window it would get from Flow, which picks it by time and returns some frames without `encode`
/// (`TestFilterNode.passesInputFrames`).
public final class TestFilterSegment {
    /// What the node's `prepare` returned.
    public let output: StreamSpec
    private let node: TestFilterNode
    private let input: StreamSpec
    private let device: any MTLDevice
    /// The first of the indices `newIndices` gives next, above those tests pass.
    private var nextIndex: UInt64 = 1 << 30

    fileprivate init(node: TestFilterNode, input: StreamSpec, output: StreamSpec, device: any MTLDevice) {
        self.node = node
        self.input = input
        self.output = output
        self.device = device
    }

    /// Runs `encode` once on the GPU: `frames`, `window.before + 1 + window.after` buffers like `makeSegment`'s `input` in
    /// time order, into a new IOSurface-backed buffer of `output`, which it returns once the GPU finished, with its GPU
    /// time. `indices` are the frames' `Metal4WindowFrame.index`: repeat one, with its buffer, for an edge, skip one for a
    /// gap, and pass the same one again for the same frame in a later call. By default they are consecutive and new to the
    /// node, as after a seek.
    public func encode(
        _ frames: [CVPixelBuffer],
        indices: [UInt64]? = nil,
        position: Double = 0
    ) throws(ModuleError) -> (output: CVPixelBuffer, gpuTime: Duration) {
        let made = try encode(frames, indices: indices ?? newIndices(like: consecutive), position: position, runs: 1)
        return (made.output, made.times[0])
    }

    /// Heap allocations of one `encode` on the calling thread, which Flow forbids, as
    /// `TestDisplayNode.encodeAllocations`: it runs twice into one encoder, the first to warm up, and the GPU runs neither.
    /// The frames are new to the node both times, so that it does all the work it caches: `indices` only say which repeat
    /// and where one is skipped.
    public func encodeAllocations(
        _ frames: [CVPixelBuffer],
        indices: [UInt64]? = nil,
        position: Double = 0
    ) throws(ModuleError) -> Int {
        let pattern = indices ?? consecutive
        let first = newIndices(like: pattern)
        let second = newIndices(like: pattern)
        let output = try TestFilterNode.makeBuffer(output)
        var allocations: Int?
        try withPass(frames, indices: first, position: position, output: output) { pass, gpu, resident throws(ModuleError) in
            let (ctx, encode, count) = (node.node.vtable.ctx, node.filter.encode, frames.count)
            try gpu.run(resident: resident, residencySet: node.residencySet, frames: 0) { encoder in
                encode?(ctx, encoder, pass.pass)
                for frame in 0..<count {
                    pass.window[frame].index = second[frame]
                }
                allocations = countAllocations { encode?(ctx, encoder, pass.pass) }
            }
        }
        guard let allocations else { throw ModuleError(.failed, "another malloc logger is installed") }
        return allocations
    }

    /// `runs` runs of one frame for each of the window's, all of one index, into one buffer.
    fileprivate func repeating(_ frame: CVPixelBuffer, runs: Int) throws(ModuleError) -> (output: CVPixelBuffer, times: [Duration]) {
        let count = node.window.count
        return try encode(
            [CVPixelBuffer](repeating: frame, count: count),
            indices: newIndices(like: [UInt64](repeating: 0, count: count)),
            position: 0,
            runs: runs
        )
    }

    private var consecutive: [UInt64] { (0..<UInt64(node.window.count)).map(\.self) }

    /// Indices no `encode` had, with the differences of `pattern`.
    private func newIndices(like pattern: [UInt64]) -> [UInt64] {
        let first = pattern.min() ?? 0
        let indices = pattern.map { $0 - first + nextIndex }
        nextIndex = (indices.max() ?? nextIndex) + 2
        return indices
    }

    private func encode(
        _ frames: [CVPixelBuffer],
        indices: [UInt64],
        position: Double,
        runs: Int
    ) throws(ModuleError) -> (output: CVPixelBuffer, times: [Duration]) {
        let output = try TestFilterNode.makeBuffer(output)
        let times = try withPass(frames, indices: indices, position: position, output: output) { pass, gpu, resident throws(ModuleError) in
            let (ctx, encode) = (node.node.vtable.ctx, node.filter.encode)
            return try gpu.run(resident: resident, residencySet: node.residencySet, frames: runs) { encode?(ctx, $0, pass.pass) }
        }
        return (output, times)
    }

    /// The FlowMetal4FramePass of an `encode`, and its window's frames.
    private struct Pass {
        let pass: UnsafePointer<FlowMetal4FramePass>
        let window: UnsafeMutableBufferPointer<FlowMetal4WindowFrame>
    }

    /// Fills a pass, which allocates nothing after, as Flow's adapter does.
    private func withPass<Result>(
        _ frames: [CVPixelBuffer],
        indices: [UInt64],
        position: Double,
        output: CVPixelBuffer,
        _ body: (Pass, GPUPass, [any MTLTexture]) throws(ModuleError) -> Result
    ) throws(ModuleError) -> Result {
        let window = node.window
        guard frames.count == window.count, indices.count == window.count, indices == indices.sorted() else {
            throw ModuleError(.failed, "pass \(window.count) frames, with an index each in increasing order")
        }
        guard (0..<1).contains(position) else { throw ModuleError(.failed, "position \(position) is not in 0..<1") }
        for frame in frames {
            try check(frame)
        }
        var planes: [(any MTLTexture)?] = []
        for frame in frames {
            planes += try TestFilterNode.planes(of: frame, format: input.pixelFormat, device: device) as [(any MTLTexture)?]
        }
        let count = planes.count / frames.count
        let outputPlanes = try TestFilterNode.planes(of: output, format: self.output.pixelFormat, device: device)
        planes += outputPlanes as [(any MTLTexture)?]
        let gpu = try GPUPass(uniforms: nil)
        var windowFrames = indices.map { index in
            var frame = FlowMetal4WindowFrame.empty()
            frame.plane_count = UInt32(count)
            frame.index = index
            return frame
        }
        return try planes.withUnsafeBufferPointer { planes throws(ModuleError) in
            try windowFrames.withUnsafeMutableBufferPointer { frames throws(ModuleError) in
                for frame in frames.indices {
                    frames[frame].planes = planes.baseAddress.map { $0 + frame * count }
                }
                let pointers = frames.indices.map { frame in frames.baseAddress.map { UnsafePointer($0 + frame) } }
                return try pointers.withUnsafeBufferPointer { pointers throws(ModuleError) in
                    var pass = FlowMetal4FramePass.empty()
                    pass.input = frames[window.before].planes
                    pass.input_count = UInt32(count)
                    pass.output = planes.baseAddress.map { $0 + frames.count * count }
                    pass.output_count = UInt32(outputPlanes.count)
                    if node.usesWindow {
                        pass.window = pointers.baseAddress
                        pass.window_count = UInt32(pointers.count)
                        pass.position = position
                    }
                    return try withUnsafePointer(to: pass) { pass throws(ModuleError) in
                        try body(Pass(pass: pass, window: frames), gpu, planes.compactMap(\.self))
                    }
                }
            }
        }
    }

    /// Whether `frame` is of the size and layout `prepare` got.
    private func check(_ frame: CVPixelBuffer) throws(ModuleError) {
        let type = CVPixelBufferGetPixelFormatType(frame)
        let size = PixelSize(width: CVPixelBufferGetWidth(frame), height: CVPixelBufferGetHeight(frame))
        guard type == input.pixelFormat.rawValue || type == input.pixelFormat.fullRangeType, size == input.size else {
            throw ModuleError(.failed, "a frame of another size or layout than the segment's input")
        }
    }
}

extension TestFilterNode {
    /// An IOSurface-backed buffer of `spec`, of CoreVideo's full-range type for a full-range spec where one exists.
    fileprivate static func makeBuffer(_ spec: StreamSpec) throws(ModuleError) -> CVPixelBuffer {
        let type = spec.color.range == .full ? spec.pixelFormat.fullRangeType : spec.pixelFormat.rawValue
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, spec.size.width, spec.size.height, type, attributes, &buffer) == kCVReturnSuccess, let buffer else {
            throw ModuleError(.failed, "cannot make a \(spec.size.width) × \(spec.size.height) buffer of \(type)")
        }
        return buffer
    }

    /// Textures of `buffer`'s planes, as Flow's segment views them.
    fileprivate static func planes(of buffer: CVPixelBuffer, format: VideoPixelFormat, device: any MTLDevice) throws(ModuleError) -> [any MTLTexture] {
        guard let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue(), let formats = format.planes else {
            throw ModuleError(.failed, "not an IOSurface-backed buffer of a layout Flow knows")
        }
        let isPlanar = CVPixelBufferIsPlanar(buffer)
        return try formats.enumerated().map { plane, pixelFormat throws(ModuleError) in
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: pixelFormat,
                width: isPlanar ? CVPixelBufferGetWidthOfPlane(buffer, plane) : CVPixelBufferGetWidth(buffer),
                height: isPlanar ? CVPixelBufferGetHeightOfPlane(buffer, plane) : CVPixelBufferGetHeight(buffer),
                mipmapped: false
            )
            descriptor.usage = [.shaderRead, .shaderWrite]
            descriptor.storageMode = .shared
            guard let texture = device.makeTexture(descriptor: descriptor, iosurface: surface, plane: plane) else {
                throw ModuleError(.failed, "cannot view plane \(plane)")
            }
            return texture
        }
    }
}

extension Rational {
    /// For positive ones.
    fileprivate func isGreater(than other: Rational) -> Bool {
        Int64(numerator) * Int64(other.denominator) > Int64(other.numerator) * Int64(denominator)
    }
}

extension VideoPixelFormat {
    /// Each plane's texture format, by its components and bytes per sample; `nil` for a layout this SDK does not know.
    var planes: [MTLPixelFormat]? {
        switch self {
        case .nv12, .nv16, .nv24: [.r8Unorm, .rg8Unorm]
        case .p010, .p210, .p410: [.r16Unorm, .rg16Unorm]
        case .gray: [.r8Unorm]
        case .gray10: [.r16Unorm]
        case .yuv420p, .yuv422p, .yuv444p: [.r8Unorm, .r8Unorm, .r8Unorm]
        case .yuv420p10, .yuv422p10, .yuv444p10: [.r16Unorm, .r16Unorm, .r16Unorm]
        default: nil
        }
    }
}
