@testable import FlowFFmpeg
import FlowMedia
import FlowModuleAPI
import FlowTestSupport
import Foundation
import Testing

/// AV1's format from the av1C record and the first keyframe's OBUs (docs/architecture/modules.md#ffmpeg).
struct AV1Tests {
    func videoFormat(_ fixture: Fixture) throws -> VideoFormat {
        let demuxer = try FFmpegDemuxerFactory().make(fixture.source(), opener: NoMediaOpener())
        for track in demuxer.tracks {
            if case .video(let format) = track.format { return format }
        }
        throw UnexpectedTrack()
    }

    // MARK: Containers

    /// No colr box: color comes from the sequence header.
    @Test func mp4TakesColorFromTheSequenceHeader() throws {
        let format = try videoFormat(.av1AAC)
        #expect(format.codec == .av1)
        #expect(format.profile == 0)
        #expect(format.bitDepth == 8)
        #expect(format.chromaFormat == .yuv420)
        #expect(format.chromaBitDepth == 8)
        #expect(format.size == PixelSize(width: 320, height: 180))
        #expect(format.color.primaries == .bt709 && format.color.transfer == .bt709 && format.color.matrix == .bt709)
        #expect(format.color.range == .limited)
        #expect(format.hdr == nil)
        #expect(format.extradata.first == 0x81, "The av1C record as the container stores it")
    }

    /// HDR10 metadata only in metadata OBUs, which the first keyframe carries.
    @Test func matroskaTakesHDR10FromMetadataOBUs() throws {
        let format = try videoFormat(.av1TenBitHDR10MKV)
        #expect(format.bitDepth == 10)
        #expect(format.chromaFormat == .yuv420)
        #expect(format.color.primaries == .bt2020 && format.color.transfer == .smpte2084 && format.color.matrix == .bt2020NCL)
        let hdr = try #require(format.hdr)
        #expect(hdr.maxCLL == 1000 && hdr.maxFALL == 400)
        #expect(hdr.displayLuminance.map { abs($0.upperBound - 1000) < 0.01 && abs($0.lowerBound - 0.0001) < 0.0001 } == true)
        let expected: [SIMD2<Double>] = [[0.68, 0.32], [0.265, 0.69], [0.15, 0.06], [0.3127, 0.329]]
        #expect(zip(hdr.displayPrimaries, expected).allSatisfy { abs($0.x - $1.x) < 0.001 && abs($0.y - $1.y) < 0.001 })
        #expect(hdr.displayPrimaries.count == 4, "Red, green, blue, white")
    }

    @Test(arguments: [(Fixture.av1GrainWebM, 0, ChromaFormat.yuv420), (.av1YUV444MKV, 1, .yuv444)])
    func profileAndSubsampling(_ fixture: Fixture, _ profile: Int, _ chroma: ChromaFormat) throws {
        let format = try videoFormat(fixture)
        #expect(format.profile == profile)
        #expect(format.chromaFormat == chroma)
        #expect(format.color.matrix == .bt709)
    }

    // MARK: Record

    @Test(arguments: [
        ([UInt8]([0x81, 0x08, 0x0C, 0x00]), 0, 8, 8, ChromaFormat.yuv420),
        ([0x81, 0x29, 0x40, 0x00], 1, 9, 10, .yuv444),
        ([0x81, 0x4D, 0x68, 0x00], 2, 13, 12, .yuv422),
        ([0x81, 0x00, 0x1C, 0x00], 0, 0, 8, .monochrome),
    ])
    func recordHeader(_ record: [UInt8], _ profile: Int, _ level: Int, _ depth: Int, _ chroma: ChromaFormat) throws {
        let header = try #require(AV1Header(record: record))
        #expect(header.profile == profile)
        #expect(header.level == level)
        #expect(header.bitDepth == depth)
        #expect(header.chromaFormat == chroma)
        #expect(!header.hasColor && header.size == nil)
    }

    @Test func rejectsOtherRecords() {
        #expect(AV1Header(record: []) == nil)
        #expect(AV1Header(record: [0x01, 0x00, 0x0C, 0x00]) == nil, "Marker bit clear")
    }

    // MARK: Precedence

    @Test func containerColorAndHDRComeFirst() throws {
        var header = try #require(AV1Header(record: [0x81, 0x08, 0x4C, 0x00]))
        header.color = ColorInfo(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL, range: .full)
        header.hasColor = true
        header.hdr = HDRMetadata(displayLuminance: 0.005...4000, maxCLL: 800, maxFALL: 200)
        let container = VideoFormat(
            codec: .av1, chromaFormat: nil, chromaBitDepth: nil, size: PixelSize(width: 3840, height: 2160),
            color: ColorInfo(primaries: .bt709, transfer: .unspecified, matrix: .unspecified, range: .limited),
            hdr: HDRMetadata(maxCLL: 1000, maxFALL: 400)
        )
        let format = TrackMapping.av1(container, header: header, hasRange: true)
        #expect(format.color == ColorInfo(primaries: .bt709, transfer: .smpte2084, matrix: .bt2020NCL, range: .limited))
        #expect(format.hdr == HDRMetadata(displayLuminance: 0.005...4000, maxCLL: 1000, maxFALL: 400))
        #expect(TrackMapping.av1(container, header: header, hasRange: false).color.range == .full)
    }
}
