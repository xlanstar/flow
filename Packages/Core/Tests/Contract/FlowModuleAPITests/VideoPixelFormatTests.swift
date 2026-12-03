import CoreVideo
import FlowMedia
import FlowModuleAPI
import Foundation
import Testing

struct VideoPixelFormatTests {
    @Test func pixelFormatMapsCoreVideoTypes() {
        for format in VideoPixelFormat.allCases {
            for range in ColorRange.allCases {
                #expect(VideoPixelFormat(cvPixelFormat: format.cvPixelFormat(range: range)) == format)
            }
        }
        #expect(VideoPixelFormat(cvPixelFormat: kCVPixelFormatType_32BGRA) == nil)
        #expect(VideoPixelFormat(cvPixelFormat: kCVPixelFormatType_422YpCbCr16BiPlanarVideoRange) == nil)
    }

    @Test(arguments: [
        (VideoPixelFormat.nv12, ChromaSubsampling.yuv420, 8, 1),
        (.p010, .yuv420, 10, 2),
        (.nv16, .yuv422, 8, 1),
        (.p210, .yuv422, 10, 2),
        (.nv24, .yuv444, 8, 1),
        (.p410, .yuv444, 10, 2),
    ])
    func pixelFormatProperties(format: VideoPixelFormat, subsampling: ChromaSubsampling, bitDepth: Int, bytesPerSample: Int) {
        #expect(format.planeLayout == .biPlanar)
        #expect(format.chromaSubsampling == subsampling)
        #expect(format.bitDepth == bitDepth)
        #expect(format.bytesPerSample == bytesPerSample)
        #expect(format.alignment == .high)
    }

    /// CoreVideo's one-component types, which have no range variants.
    @Test(arguments: [
        (VideoPixelFormat.gray, 8, 1, kCVPixelFormatType_OneComponent8),
        (.gray10, 10, 2, kCVPixelFormatType_OneComponent10),
    ])
    func lumaProperties(format: VideoPixelFormat, bitDepth: Int, bytesPerSample: Int, cvPixelFormat: OSType) {
        #expect(format.planeLayout == .luma)
        #expect(format.chromaSubsampling == nil)
        #expect(format.bitDepth == bitDepth)
        #expect(format.bytesPerSample == bytesPerSample)
        #expect(format.alignment == .high)
        #expect(ColorRange.allCases.allSatisfy { format.cvPixelFormat(range: $0) == cvPixelFormat })
    }

    @Test(arguments: [
        (VideoPixelFormat.yuv420p, ChromaSubsampling.yuv420, OSType?.some(kCVPixelFormatType_420YpCbCr8Planar)),
        (.yuv422p, .yuv422, nil),
        (.yuv444p, .yuv444, nil),
    ])
    func triPlanarProperties(format: VideoPixelFormat, subsampling: ChromaSubsampling, coreVideo: OSType?) {
        #expect(format.planeLayout == .triPlanar)
        #expect(format.chromaSubsampling == subsampling)
        #expect(format.bitDepth == 8 && format.bytesPerSample == 1)
        #expect(format.alignment == .high)
        if let coreVideo { #expect(format.cvPixelFormat(range: .limited) == coreVideo) }
    }

    /// FFmpeg's 10-bit planar layouts: the code value is the 16-bit sample.
    @Test(arguments: [
        (VideoPixelFormat.yuv420p10, ChromaSubsampling.yuv420),
        (.yuv422p10, .yuv422),
        (.yuv444p10, .yuv444),
    ])
    func lowAlignedProperties(format: VideoPixelFormat, subsampling: ChromaSubsampling) {
        #expect(format.planeLayout == .triPlanar)
        #expect(format.chromaSubsampling == subsampling)
        #expect(format.bitDepth == 10 && format.bytesPerSample == 2)
        #expect(format.alignment == .low)
        #expect(format.cvPixelFormat(range: .limited) == format.cvPixelFormat(range: .full))
    }

    /// Software decoders' layouts: three planes, or luma alone, with samples in the low bits.
    @Test(arguments: [
        (ChromaSubsampling?.some(.yuv420), 8, VideoPixelFormat?.some(.yuv420p)),
        (.yuv422, 8, .yuv422p),
        (.yuv444, 8, .yuv444p),
        (.yuv420, 10, .yuv420p10),
        (.yuv422, 10, .yuv422p10),
        (.yuv444, 10, .yuv444p10),
        (nil, 8, .gray),
        // `gray10` has its samples in the high bits.
        (nil, 10, nil),
        (.yuv420, 12, nil),
    ])
    func planarLayout(subsampling: ChromaSubsampling?, bitDepth: Int, layout: VideoPixelFormat?) {
        #expect(VideoPixelFormat(planar: subsampling, bitDepth: bitDepth) == layout)
    }

    @Test func triPlanarPlanes() {
        let layout = VideoPixelFormat.PlaneLayout.triPlanar
        #expect(layout.planeCount == 3)
        #expect((0..<3).map(layout.components(ofPlane:)) == [1, 1, 1])
        #expect((0..<3).map(layout.isChroma(plane:)) == [false, true, true])
        let size = PixelSize(width: 5, height: 3)
        #expect(VideoPixelFormat.yuv420p.planeSize(2, for: size) == PixelSize(width: 3, height: 2))
        #expect(VideoPixelFormat.yuv422p.byteCount(for: size) == 15 + 2 * 9)
    }

    /// Flow's own types make IOSurface-backed buffers whose planes CoreVideo knows, as its own types do.
    @Test(arguments: VideoPixelFormat.allCases)
    func makesIOSurfaceBuffers(_ format: VideoPixelFormat) throws {
        let size = PixelSize(width: 33, height: 17)
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            nil, size.width, size.height, format.cvPixelFormat(range: .full),
            [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &buffer
        )
        let made = try #require(buffer, "CVPixelBufferCreate: \(status)")
        #expect(CVPixelBufferGetIOSurface(made) != nil)
        let planar = CVPixelBufferIsPlanar(made)
        #expect((planar ? CVPixelBufferGetPlaneCount(made) : 1) == format.planeLayout.planeCount)
        for plane in 0..<format.planeLayout.planeCount where planar {
            let planeSize = format.planeSize(plane, for: size)
            #expect(CVPixelBufferGetWidthOfPlane(made, plane) == planeSize.width, "plane \(plane)")
            #expect(CVPixelBufferGetHeightOfPlane(made, plane) == planeSize.height, "plane \(plane)")
        }
    }

    @Test func lumaPlanes() {
        let layout = VideoPixelFormat.PlaneLayout.luma
        #expect(layout.planeCount == 1)
        #expect(layout.components(ofPlane: 0) == 1)
        #expect(!layout.isChroma(plane: 0))
        let size = PixelSize(width: 5, height: 3)
        #expect(VideoPixelFormat.gray.planeSize(0, for: size) == size)
        #expect(VideoPixelFormat.gray10.byteCount(for: size) == 15 * 2)
    }

    @Test func biPlanarPlanes() {
        let layout = VideoPixelFormat.PlaneLayout.biPlanar
        #expect(layout.planeCount == 2)
        #expect((0..<2).map(layout.components(ofPlane:)) == [1, 2])
        #expect((0..<2).map(layout.isChroma(plane:)) == [false, true])
        let size = PixelSize(width: 5, height: 3)
        #expect(VideoPixelFormat.nv12.planeSize(0, for: size) == size)
        #expect(VideoPixelFormat.nv12.planeSize(1, for: size) == PixelSize(width: 3, height: 2))
    }

    @Test func pixelFormatIsNamed() {
        for format in VideoPixelFormat.allCases {
            #expect(VideoPixelFormat(name: format.name) == format)
            #expect(format.name == "\(format)")
        }
        #expect(VideoPixelFormat(name: "yuv420p10le") == nil)
    }

    @Test func pixelFormatByteCount() {
        #expect(VideoPixelFormat.p010.byteCount(ofPlane: 1, for: PixelSize(width: 4, height: 2)) == 2 * 2 * 2)
        #expect(VideoPixelFormat.p010.byteCount(for: PixelSize(width: 4, height: 2)) == (8 + 2 * 2) * 2)
        #expect(VideoPixelFormat.nv16.byteCount(for: PixelSize(width: 4, height: 2)) == 8 + 2 * (2 * 2))
        #expect(VideoPixelFormat.p410.byteCount(for: PixelSize(width: 4, height: 2)) == (8 + 2 * 8) * 2)
        #expect(VideoPixelFormat.nv12.byteCount(for: PixelSize(width: 5, height: 3)) == 15 + 2 * (3 * 2))
    }

    @Test(arguments: [
        (ChromaSubsampling.yuv420, 2, 2, PixelSize(width: 3, height: 2)),
        (.yuv422, 2, 1, PixelSize(width: 3, height: 3)),
        (.yuv444, 1, 1, PixelSize(width: 5, height: 3)),
    ])
    func chromaSubsamplingFactors(subsampling: ChromaSubsampling, horizontal: Int, vertical: Int, chroma: PixelSize) {
        #expect(subsampling.horizontalFactor == horizontal)
        #expect(subsampling.verticalFactor == vertical)
        #expect(subsampling.chromaSize(for: PixelSize(width: 5, height: 3)) == chroma)
    }

    @Test(arguments: [
        (ChromaFormat.yuv420, ChromaSubsampling?.some(.yuv420)),
        (.yuv422, .yuv422),
        (.yuv444, .yuv444),
        (.monochrome, nil),
        (.subsampled(log2Horizontal: 2, log2Vertical: 0), nil), // 4:1:1
        (.subsampled(log2Horizontal: 2, log2Vertical: 2), nil), // 4:1:0
        (.subsampled(log2Horizontal: 0, log2Vertical: 1), nil), // 4:4:0
    ])
    func onlyBiPlanarFormatsHaveALayout(format: ChromaFormat, expected: ChromaSubsampling?) {
        #expect(ChromaSubsampling(format) == expected)
    }
}
