public import CoreVideo
import Darwin
import FlowModuleABI
public import FlowModuleSDK
import Foundation
public import Metal

/// A `FlowFrameNode` of runtime `metal4` a node type of the Frame Graph made, read as Flow reads it; `run` encodes it as
/// Flow's segment does. Its `destroy` runs on the main thread, as in Flow.
public final class TestFilterNode: @unchecked Sendable {
    // @unchecked Sendable: immutable; the ABI lets the node's functions run on the threads it names.
    public let id: String
    /// What Flow read from `pixel_formats`: the layouts it knows, in order.
    public let pixelFormats: [VideoPixelFormat]
    private let node: ModuleObject<FlowFrameNode>
    private let filter: FlowMetal4FilterNode

    /// Reads `vtable`'s runtime interface, valid only during `make`. `metal4Refusal` is why `frame.node.metal4` cannot be
    /// used, if it cannot; `maker`, the type, is released after the node's `destroy`.
    init(id: String, vtable: FlowFrameNode, metal4Refusal: ModuleError?, lifetime: ModuleLifetime, maker: AnyObject) throws(ModuleError) {
        let runtime = vtable.runtime.string
        guard runtime == FLOW_RUNTIME_METAL4 else { throw ModuleError(.incompatible, "runtime \(runtime) is unknown") }
        if let metal4Refusal { throw metal4Refusal }
        guard let interface = vtable.runtime_interface else { throw ModuleError(.failed, "FlowFrameNode.runtime_interface is NULL") }
        let filter = FlowMetal4FilterNode(reading: interface.assumingMemoryBound(to: FlowMetal4FilterNode.self))
        try require([("prepare", filter.prepare != nil), ("encode", filter.encode != nil)], in: "FlowMetal4FilterNode")
        let codes = filter.pixel_formats.map { Array(UnsafeBufferPointer(start: $0, count: Int(filter.pixel_format_count))) } ?? []
        let pixelFormats = codes.map(VideoPixelFormat.init(rawValue:)).filter { $0.planes != nil }
        guard !pixelFormats.isEmpty else { throw ModuleError(.failed, "FlowMetal4FilterNode.pixel_formats has no layout Flow knows") }
        self.id = id
        self.pixelFormats = pixelFormats
        self.filter = filter
        node = ModuleObject(vtable, lifetime: lifetime, maker: maker)
    }

    deinit {
        guard pthread_main_np() == 0 else { return }
        let node = node
        DispatchQueue.main.async { withExtendedLifetime(node) {} }
    }

    /// As Flow's segment does once: `output` starts as `input`; throws, as the segment, for a layout the node does not
    /// read or a changed frame rate.
    public func prepare(input: StreamSpec, device: any MTLDevice) throws(ModuleError) -> StreamSpec {
        guard pixelFormats.contains(input.pixelFormat) else { throw ModuleError(.failed, "\(id) does not read \(input.pixelFormat.rawValue)") }
        var flowInput = FlowStreamSpec.empty()
        input.write(to: &flowInput)
        var output = flowInput
        let ctx = node.vtable.ctx
        try checked { filter.prepare?(ctx, &flowInput, device, &output, $0) ?? FLOW_ERROR_FAILED }
        let spec = StreamSpec(output)
        guard spec.frameRate == input.frameRate else { throw ModuleError(.failed, "\(id) changes the frame rate") }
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
    /// finished. Throws `.incompatible` without Metal 4.
    public func run(_ input: CVPixelBuffer, color: ColorInfo = ColorInfo(), frameRate: Rational? = nil) throws(ModuleError) -> CVPixelBuffer {
        try encode(input, color: color, frameRate: frameRate, frames: 1).output
    }

    /// GPU time of each of `frames` frames of the node, for a benchmark: what `run` runs, as `TestDisplayNode.gpuTimes`.
    public func gpuTimes(
        _ input: CVPixelBuffer,
        color: ColorInfo = ColorInfo(),
        frameRate: Rational? = nil,
        frames: Int
    ) throws(ModuleError) -> [Duration] {
        try encode(input, color: color, frameRate: frameRate, frames: frames).times
    }

    private func encode(
        _ input: CVPixelBuffer,
        color: ColorInfo,
        frameRate: Rational?,
        frames: Int
    ) throws(ModuleError) -> (output: CVPixelBuffer, times: [Duration]) {
        guard let device = MTLCreateSystemDefaultDevice(), device.supportsFamily(.metal4) else { throw ModuleError(.incompatible, "no Metal 4 GPU") }
        let type = CVPixelBufferGetPixelFormatType(input)
        guard let format = pixelFormats.first(where: { $0.rawValue == type || $0.fullRangeType == type }) else {
            throw ModuleError(.failed, "\(id) does not read \(type)")
        }
        let size = PixelSize(width: CVPixelBufferGetWidth(input), height: CVPixelBufferGetHeight(input))
        let spec = try prepare(input: StreamSpec(size: size, pixelFormat: format, color: color, frameRate: frameRate), device: device)
        let output = try Self.makeBuffer(spec)
        let inputPlanes: [(any MTLTexture)?] = try Self.planes(of: input, format: format, device: device)
        let outputPlanes: [(any MTLTexture)?] = try Self.planes(of: output, format: spec.pixelFormat, device: device)
        let gpu = try GPUPass(uniforms: nil)
        let (ctx, encode) = (node.vtable.ctx, filter.encode)
        let times = try inputPlanes.withUnsafeBufferPointer { input throws(ModuleError) in
            try outputPlanes.withUnsafeBufferPointer { output throws(ModuleError) in
                var pass = FlowMetal4FramePass.empty()
                pass.input = input.baseAddress
                pass.input_count = UInt32(input.count)
                pass.output = output.baseAddress
                pass.output_count = UInt32(output.count)
                return try gpu.run(resident: (inputPlanes + outputPlanes).compactMap(\.self), residencySet: residencySet, frames: frames) { encoder in
                    encode?(ctx, encoder, &pass)
                }
            }
        }
        return (output, times)
    }

    /// An IOSurface-backed buffer of `spec`, of CoreVideo's full-range type for a full-range spec where one exists.
    private static func makeBuffer(_ spec: StreamSpec) throws(ModuleError) -> CVPixelBuffer {
        let type = spec.color.range == .full ? spec.pixelFormat.fullRangeType : spec.pixelFormat.rawValue
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, spec.size.width, spec.size.height, type, attributes, &buffer) == kCVReturnSuccess, let buffer else {
            throw ModuleError(.failed, "cannot make a \(spec.size.width) × \(spec.size.height) buffer of \(type)")
        }
        return buffer
    }

    /// Textures of `buffer`'s planes, as Flow's segment views them.
    private static func planes(of buffer: CVPixelBuffer, format: VideoPixelFormat, device: any MTLDevice) throws(ModuleError) -> [any MTLTexture] {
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
