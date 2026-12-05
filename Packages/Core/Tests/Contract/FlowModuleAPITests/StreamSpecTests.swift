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

    /// Soft telecine: the film's rate, paced on the field grid its frames fall on; otherwise on the frame rate.
    @Test func pacingFollowsTheTimeGrid() {
        var video = VideoFormat(
            codec: .h264, chromaFormat: .yuv420, chromaBitDepth: 8, size: PixelSize(width: 720, height: 480),
            frameRate: FrameRate(24_000, 1001), timeGrid: FrameRate(60_000, 1001)
        )
        let telecined = StreamSpec(video: video, pixelFormat: .nv12)
        #expect(telecined.frameRate == FrameRate(24_000, 1001) && telecined.timeGrid == FrameRate(60_000, 1001))
        #expect(telecined.pacingRate == FrameRate(60_000, 1001))
        video.timeGrid = nil
        #expect(StreamSpec(video: video, pixelFormat: .nv12).pacingRate == FrameRate(24_000, 1001))
    }
}
