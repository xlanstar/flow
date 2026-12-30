import FlowMedia
import FlowMetal
import FlowModuleABI
import FlowModuleAPI
import Metal

/// A FlowFrameNode as the node protocol of its runtime.
enum NativeFrameNode {
    /// Wraps `node`; `metal4Refusal` and `windowRefusal` are why `frame.node.metal4` and `frame.node.window` cannot be
    /// used, if they cannot.
    static func make(
        id: String,
        node: ModuleObject<FlowFrameNode>,
        metal4Refusal: String?,
        windowRefusal: String?,
        releases: MainThreadRelease
    ) throws(NativeModuleError) -> any RenderNode {
        let vtable = node.vtable
        let runtime = vtable.runtime.string
        guard runtime == FLOW_RUNTIME_METAL4 else { throw .incompatible("runtime \(runtime) is unknown") }
        if let metal4Refusal { throw .incompatible(metal4Refusal) }
        guard let interface = vtable.runtime_interface else { throw .missingFunction("FlowFrameNode.runtime_interface") }
        let filter = FlowMetal4FilterNode(reading: interface.assumingMemoryBound(to: FlowMetal4FilterNode.self))
        guard filter.prepare != nil else { throw .missingFunction("FlowMetal4FilterNode.prepare") }
        guard filter.encode != nil else { throw .missingFunction("FlowMetal4FilterNode.encode") }
        let window = FrameWindow(before: Int(filter.frames_before), after: Int(filter.frames_after))
        let passesInputFrames = filter.passes_input_frames != 0
        if let windowRefusal, window != .single || passesInputFrames { throw .incompatible(windowRefusal) }
        guard window.before <= FrameWindow.maximum, window.after <= FrameWindow.maximum else {
            throw .invalid("\(id) reads more than \(FrameWindow.maximum) frames before or after")
        }
        let codes = filter.pixel_formats.map { Array(UnsafeBufferPointer(start: $0, count: Int(filter.pixel_format_count))) } ?? []
        // Layouts of a later header are left out, so a module may list them first.
        let pixelFormats = codes.compactMap { VideoPixelFormat(cvPixelFormat: $0) }
        guard !pixelFormats.isEmpty else { throw .invalid("FlowMetal4FilterNode.pixel_formats has no layout Flow knows") }
        return NativeMetal4FilterNode(
            id: id, node: node, filter: filter, pixelFormats: pixelFormats, window: window, passesInputFrames: passesInputFrames, releases: releases
        )
    }
}

/// The module's FlowFrameNode for FLOW_RUNTIME_METAL4 as a Metal4FilterNode, which `Metal4FrameSegment` runs with
/// Flow's own.
// @unchecked Sendable: immutable; the ABI lets the module's functions run on the threads it names.
final class NativeMetal4FilterNode: Metal4FilterNode, @unchecked Sendable {
    let descriptor: NodeDescriptor
    let pixelFormats: [VideoPixelFormat]
    let window: FrameWindow
    let passesInputFrames: Bool
    private let filter: FlowMetal4FilterNode
    private let ctx: UnsafeMutableRawPointer?
    /// Holds the node, whose `destroy` must run on the main thread.
    private let node: MainThreadRelease.Entry
    private let releases: MainThreadRelease

    init(
        id: String,
        node: ModuleObject<FlowFrameNode>,
        filter: FlowMetal4FilterNode,
        pixelFormats: [VideoPixelFormat],
        window: FrameWindow,
        passesInputFrames: Bool,
        releases: MainThreadRelease
    ) {
        descriptor = NodeDescriptor(id: id, placement: .frame)
        self.pixelFormats = pixelFormats
        self.window = window
        self.passesInputFrames = passesInputFrames
        self.filter = filter
        ctx = node.vtable.ctx
        self.node = MainThreadRelease.Entry(node)
        self.releases = releases
    }

    deinit {
        releases.push(node)
    }

    func setQuality(_ level: Int) {}

    /// `output` starts as `input`, so the module writes only what differs; what FlowStreamSpec lacks is the input's.
    func prepare(input: StreamSpec, device: any MTLDevice) throws -> StreamSpec {
        var flowInput = FlowStreamSpec(input)
        var output = flowInput
        let (code, message) = withModuleError { filter.prepare?(ctx, &flowInput, device, &output, $0) ?? FLOW_ERROR_FAILED }
        guard code == FLOW_OK else { throw NativeModuleError.prepareFailed(NativeModuleError.failed(code: code, message: message).description) }
        guard let pixelFormat = VideoPixelFormat(cvPixelFormat: output.pixel_format) else {
            throw NativeModuleError.invalid("output pixel format \(output.pixel_format) is unknown")
        }
        guard output.width > 0, output.height > 0 else { throw NativeModuleError.invalid("output size \(output.width)×\(output.height)") }
        var spec = input
        spec.size = PixelSize(width: Int(output.width), height: Int(output.height))
        spec.pixelFormat = pixelFormat
        // The input's own when unchanged: codes do not tell every ColorInfo apart.
        if !output.hasColor(of: flowInput) {
            spec.color = ColorInfo(
                primaries: output.color_primaries, transfer: output.color_transfer, matrix: output.color_matrix,
                range: output.color_range, chromaLocation: output.chroma_location
            )
        }
        let rate = output.frame_rate_numerator > 0 && output.frame_rate_denominator > 0
        spec.frameRate = rate ? FrameRate(output.frame_rate_numerator, output.frame_rate_denominator) : nil
        return spec
    }

    // Frame Graph task: the pass, the frames of its window, and all their planes on the stack.
    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4FramePass) {
        let frameCount = window.before + 1 + window.after
        // The same for each frame of the window: they are of one spec.
        let inputCount = pass.input.count, outputCount = pass.output.count
        withUnsafeTemporaryAllocation(of: (any MTLTexture)?.self, capacity: frameCount * inputCount + outputCount) { planes in
            withUnsafeTemporaryAllocation(of: FlowMetal4WindowFrame.self, capacity: frameCount) { frames in
                withUnsafeTemporaryAllocation(of: UnsafePointer<FlowMetal4WindowFrame>?.self, capacity: frameCount) { pointers in
                    let firstPlane = UnsafePointer(planes.baseAddress.unsafelyUnwrapped)
                    let firstFrame = UnsafePointer(frames.baseAddress.unsafelyUnwrapped)
                    var index = 0
                    while index < frameCount {
                        let frame = pass.frame(index - window.before)
                        var plane = 0
                        while plane < inputCount {
                            planes.initializeElement(at: index * inputCount + plane, to: frame.planes[plane])
                            plane += 1
                        }
                        var flow = FlowMetal4WindowFrame.empty()
                        flow.planes = firstPlane + index * inputCount
                        flow.plane_count = UInt32(inputCount)
                        flow.index = frame.index
                        frames.initializeElement(at: index, to: flow)
                        pointers.initializeElement(at: index, to: firstFrame + index)
                        index += 1
                    }
                    let output = frameCount * inputCount
                    index = 0
                    while index < outputCount {
                        planes.initializeElement(at: output + index, to: pass.output[index])
                        index += 1
                    }
                    var flow = FlowMetal4FramePass.empty()
                    flow.input = firstPlane + window.before * inputCount
                    flow.input_count = UInt32(inputCount)
                    flow.output = firstPlane + output
                    flow.output_count = UInt32(outputCount)
                    flow.window = UnsafePointer(pointers.baseAddress.unsafelyUnwrapped)
                    flow.window_count = UInt32(frameCount)
                    flow.position = pass.position
                    filter.encode?(ctx, encoder, &flow)
                    _ = planes.deinitialize()
                }
            }
        }
    }

    var residencySet: (any MTLResidencySet)? {
        filter.residency_set?(ctx)
    }
}

extension FlowStreamSpec {
    init(_ spec: StreamSpec) {
        self = .empty()
        width = Int32(clamping: spec.size.width)
        height = Int32(clamping: spec.size.height)
        pixel_format = spec.pixelFormat.cvPixelFormat(range: .limited)
        frame_rate_numerator = spec.frameRate?.numerator ?? 0
        frame_rate_denominator = spec.frameRate?.denominator ?? 0
        color_primaries = UInt8(clamping: spec.color.primaries.h273)
        color_transfer = UInt8(clamping: spec.color.transfer.h273)
        color_matrix = UInt8(clamping: spec.color.matrix.h273)
        color_range = spec.color.abiRange
        chroma_location = spec.color.abiChromaLocation
    }

    func hasColor(of other: Self) -> Bool {
        (color_primaries, color_transfer, color_matrix, color_range, chroma_location)
            == (other.color_primaries, other.color_transfer, other.color_matrix, other.color_range, other.chroma_location)
    }
}
