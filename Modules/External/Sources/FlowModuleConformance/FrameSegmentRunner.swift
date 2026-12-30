import CoreVideo
import FlowMedia
@_spi(Benchmark) import FlowMetal
import FlowModuleAPI
import FlowTestSupport
import Metal

/// Runs Frame Graph nodes through the segment `Metal4DisplayRuntime` makes of them, as Flow does, on frames whose samples
/// are each component's value; shared with FlowExternalTests.
enum FrameSegmentRunner {
    static let size = PixelSize(width: 4, height: 4)
    /// Of the frames the nodes read.
    static let frameRate = FrameRate(24)

    /// An output frame: its time, and the mean of each component's samples (Y′, Cb, Cr).
    struct Output {
        let pts: MediaTime
        let values: [Float]
    }

    /// Every frame the segment of `nodes` outputs for frames of its first node's first layout, `size` large and one after
    /// the other at `frameRate`, whose components are each of `inputs` (Y′, Cb, Cr), and the segment's spec. Samples are
    /// normalized as the layout stores them.
    static func run(_ nodes: [any RenderNode], inputs: [[Float]], size: PixelSize = size) async throws -> (spec: StreamSpec, outputs: [Output]) {
        // Without a `Metal4DisplayRuntime`, whose shader library this tool does not come with.
        guard let device = MTLCreateSystemDefaultDevice(), device.supportsFamily(.metal4) else { throw NodePassRunner.RunnerError.noMetal4 }
        guard let format = (nodes.first as? any Metal4FilterNode)?.pixelFormats.first else { throw ScenarioFailure("the nodes read no layout") }
        let spec = StreamSpec(size: size, pixelFormat: format, color: .bt709, geometry: .identity, frameRate: frameRate)
        let frames = try inputs.enumerated().map { index, values in
            try VideoFrame(
                pixelBuffer: makeBuffer(spec, values: values), pts: frameRate.frameDuration * Int64(index), duration: frameRate.frameDuration,
                color: spec.color, geometry: spec.geometry, generation: 0
            )
        }
        let segment = try Metal4DisplayRuntime.makeSegment(nodes, input: MockRootSource(spec: spec, frames: frames), maxHeldFrames: 1, device: device)
        var outputs: [Output] = []
        while let output = try await segment.next() {
            outputs.append(Output(pts: output.pts, values: values(of: output.pixelBuffer, format: segment.spec.pixelFormat)))
        }
        guard !outputs.isEmpty else { throw ScenarioFailure("the segment output no frame") }
        return (segment.spec, outputs)
    }

    /// The component of each plane sample: Y′ in plane 0, then Cb and Cr, interleaved or a plane each.
    private static func component(plane: Int, sample: Int, format: VideoPixelFormat) -> Int {
        plane == 0 ? 0 : format.planeLayout.components(ofPlane: plane) == 2 ? 1 + sample % 2 : plane
    }

    private static func makeBuffer(_ spec: StreamSpec, values: [Float]) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        CVPixelBufferCreate(nil, spec.size.width, spec.size.height, spec.pixelFormat.cvPixelFormat(range: .limited), attributes, &buffer)
        guard let buffer else { throw ScenarioFailure("cannot make a buffer of \(spec.pixelFormat)") }
        let format = spec.pixelFormat
        visit(buffer, format: format, lock: []) { pointer, plane, sample in
            let component = component(plane: plane, sample: sample, format: format)
            let value = component < values.count ? values[component] : 0
            if format.bytesPerSample == 1 {
                pointer.storeBytes(of: UInt8((value * Float(UInt8.max)).rounded()), as: UInt8.self)
            } else {
                pointer.storeBytes(of: UInt16((value * Float(UInt16.max)).rounded()), as: UInt16.self)
            }
        }
        return buffer
    }

    /// The mean of each component's samples.
    private static func values(of buffer: CVPixelBuffer, format: VideoPixelFormat) -> [Float] {
        var sums: [Float] = [0, 0, 0], counts: [Float] = [0, 0, 0]
        visit(buffer, format: format, lock: .readOnly) { pointer, plane, sample in
            let value = format.bytesPerSample == 1
                ? Float(pointer.load(as: UInt8.self)) / Float(UInt8.max)
                : Float(pointer.load(as: UInt16.self)) / Float(UInt16.max)
            let component = component(plane: plane, sample: sample, format: format)
            sums[component] += value
            counts[component] += 1
        }
        return zip(sums, counts).filter { $0.1 > 0 }.map { $0.0 / $0.1 }
    }

    /// Calls `body` with each sample's address, its plane, and its index in its row.
    private static func visit(
        _ buffer: CVPixelBuffer,
        format: VideoPixelFormat,
        lock: CVPixelBufferLockFlags,
        _ body: (UnsafeMutableRawPointer, Int, Int) -> Void
    ) {
        CVPixelBufferLockBaseAddress(buffer, lock)
        defer { CVPixelBufferUnlockBaseAddress(buffer, lock) }
        let planar = CVPixelBufferIsPlanar(buffer)
        for plane in 0..<format.planeLayout.planeCount {
            guard let base = planar ? CVPixelBufferGetBaseAddressOfPlane(buffer, plane) : CVPixelBufferGetBaseAddress(buffer) else { continue }
            let stride = planar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) : CVPixelBufferGetBytesPerRow(buffer)
            let width = (planar ? CVPixelBufferGetWidthOfPlane(buffer, plane) : CVPixelBufferGetWidth(buffer))
                * format.planeLayout.components(ofPlane: plane)
            let height = planar ? CVPixelBufferGetHeightOfPlane(buffer, plane) : CVPixelBufferGetHeight(buffer)
            for y in 0..<height {
                for x in 0..<width {
                    body(base + y * stride + x * format.bytesPerSample, plane, x)
                }
            }
        }
    }
}
