import FlowMedia
import FlowModuleAPI
import Testing

struct StreamSpecTests {
    @Test("A video format and the decoder's pixel format give the spec")
    func specFromVideoAndPixelFormat() {
        let video = VideoFormat(
            codec: .hevc,
            bitDepth: 10,
            chromaFormat: .yuv420,
            chromaBitDepth: 10,
            size: PixelSize(width: 3840, height: 2160),
            color: ColorInfo(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL, range: .limited),
            hdr: HDRMetadata(maxCLL: 1000),
            geometry: FrameGeometry(rotation: .clockwise90),
            frameRate: FrameRate(24_000, 1001)
        )
        #expect(StreamSpec(video: video, pixelFormat: .p010) == StreamSpec(
            size: video.size,
            pixelFormat: .p010,
            color: video.color,
            hdr: video.hdr,
            geometry: video.geometry,
            frameRate: video.frameRate
        ))
    }
}
