import CoreVideo
import FlowMedia
import FlowModuleAPI
import Testing

/// Pools make IOSurface-backed, Metal-compatible buffers and refuse more than their allocation threshold.
struct PixelBufferPoolTests {
    private static let size = PixelSize(width: 64, height: 36)

    @Test func buffersAreIOSurfaceBackedAndMetalCompatible() throws {
        let pool = try PixelBufferPool(pixelFormat: .yuv420p10, range: .full, size: Self.size, allocationThreshold: 1)
        guard case .buffer(let buffer) = pool.makeBuffer() else {
            Issue.record("no buffer")
            return
        }
        #expect(CVPixelBufferGetIOSurface(buffer) != nil)
        #expect(CVPixelBufferGetPixelFormatType(buffer) == VideoPixelFormat.yuv420p10.cvPixelFormat(range: .full))
        #expect(CVPixelBufferGetWidth(buffer) == Self.size.width && CVPixelBufferGetHeight(buffer) == Self.size.height)
        let attributes = try #require(CVPixelBufferCopyCreationAttributes(buffer) as? [String: Any])
        #expect(attributes[kCVPixelBufferMetalCompatibilityKey as String] as? Bool == true)
    }

    @Test func extendedPixelsAndAlignmentApply() throws {
        let pool = try PixelBufferPool(
            pixelFormat: .yuv420p, range: .limited, size: Self.size, allocationThreshold: 1, extendedPixels: (64, 30), alignment: 64
        )
        guard case .buffer(let buffer) = pool.makeBuffer() else {
            Issue.record("no buffer")
            return
        }
        var right = 0
        var bottom = 0
        CVPixelBufferGetExtendedPixels(buffer, nil, &right, nil, &bottom)
        #expect(right == 64 && bottom == 30)
        for plane in 0..<CVPixelBufferGetPlaneCount(buffer) {
            #expect(CVPixelBufferGetBytesPerRowOfPlane(buffer, plane).isMultiple(of: 64))
        }
    }

    @Test func thresholdRefusesMoreBuffers() throws {
        let spec = StreamSpec(size: Self.size, pixelFormat: .nv12, color: .bt709, geometry: .identity)
        let pool = try PixelBufferPool(spec, allocationThreshold: 2)
        var held: [CVPixelBuffer] = []
        for _ in 0..<2 {
            guard case .buffer(let buffer) = pool.makeBuffer() else {
                Issue.record("no buffer below the threshold")
                return
            }
            held.append(buffer)
        }
        guard case .exhausted = pool.makeBuffer() else {
            Issue.record("a buffer past the threshold")
            return
        }
        held.removeAll()
        guard case .buffer = pool.makeBuffer() else {
            Issue.record("no buffer once released")
            return
        }
    }
}
