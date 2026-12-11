import CoreVideo
import FlowMedia
@_spi(Benchmark) import FlowMetal
import FlowModuleAPI
import FlowTestSupport

/// Runs Frame Graph nodes through the segment `Metal4DisplayRuntime` makes of them, as Flow does, on one frame whose
/// samples are each component's value; shared with FlowExternalTests.
enum FrameSegmentRunner {
    static let size = PixelSize(width: 4, height: 4)

    /// Each component's value (Y′, Cb, Cr) of the frame the segment of `nodes` outputs for one of its first node's first
    /// layout whose components are `input`, and the segment's spec. Samples are normalized as the layout stores them.
    static func run(_ nodes: [any RenderNode], input: [Float]) async throws -> (spec: StreamSpec, values: [Float]) {
        let runtime: Metal4DisplayRuntime
        do {
            runtime = try Metal4DisplayRuntime()
        } catch {
            throw NodePassRunner.RunnerError.noMetal4
        }
        guard let format = runtime.requirements(for: nodes).pixelFormats.first else { throw ScenarioFailure("the nodes read no layout") }
        let spec = StreamSpec(size: size, pixelFormat: format, color: .bt709, geometry: .identity, frameRate: FrameRate(24))
        let buffer = try makeBuffer(spec, values: input)
        let frame = VideoFrame(
            pixelBuffer: buffer, pts: .zero, duration: FrameRate(24).frameDuration, color: spec.color, geometry: spec.geometry, generation: 0
        )
        let segment = try runtime.makeSegment(nodes, input: MockRootSource(spec: spec, frames: [frame]), maxHeldFrames: 1)
        guard let output = try await segment.next() else { throw ScenarioFailure("the segment output no frame") }
        return (segment.spec, values(of: output.pixelBuffer, format: segment.spec.pixelFormat))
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
