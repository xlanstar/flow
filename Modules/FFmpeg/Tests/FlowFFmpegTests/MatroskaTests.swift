@testable import FlowFFmpeg
import FlowMedia
import FlowModuleAPI
import FlowTestSupport
import Foundation
import Testing

/// Matroska and WebM through `FFmpegDemuxer` (docs/architecture/modules.md#ffmpeg).
struct MatroskaTests {
    func open(_ fixture: Fixture) throws -> FFmpegDemuxer {
        try FFmpegDemuxer(source: fixture.source(), opener: NoMediaOpener())
    }

    func video(_ demuxer: FFmpegDemuxer) throws -> VideoFormat {
        guard case .video(let format) = demuxer.tracks.first?.format else { throw UnexpectedTrack() }
        return format
    }

    func audio(_ demuxer: FFmpegDemuxer) throws -> AudioFormat {
        let track = try #require(demuxer.tracks.first { if case .audio = $0.format { true } else { false } })
        guard case .audio(let format) = track.format else { throw UnexpectedTrack() }
        return format
    }

    /// The H.264 and HEVC CodecPrivate is the avcC / hvcC record, so the track maps as from MP4; Matroska has no fourcc.
    /// FFmpeg's Matroska muxer rewrites hvcC, so the records match in content, not bytes.
    @Test(arguments: [(Fixture.h264AACMKV, Fixture.h264AAC), (.hevc10AACMKV, .hevc10AAC)])
    func codecPrivateIsTheConfigurationRecord(_ matroska: Fixture, _ mp4: Fixture) throws {
        var format = try video(open(matroska))
        var reference = try video(open(mp4))
        #expect(format.codecTag == nil)
        #expect(format.extradata.first == 1)
        (format.extradata, reference.extradata, reference.codecTag) = ([], [], nil)
        #expect(format == reference)
    }

    /// The contract's `extradata` is an ISO BMFF record; Annex B CodecPrivate without a complete parameter set is dropped.
    @Test func incompleteAnnexBIsNoConfigurationRecord() {
        let annexB: [UInt8] = [0, 0, 0, 1, 0x67, 0x64, 0, 0x1F]
        #expect(TrackMapping.configurationRecord(.h264, annexB).isEmpty)
        #expect(TrackMapping.configurationRecord(.hevc, annexB).isEmpty)
        #expect(TrackMapping.configurationRecord(.h264, [1, 0x64, 0, 0x1F]) == [1, 0x64, 0, 0x1F])
        #expect(TrackMapping.configurationRecord(.opus, annexB) == annexB, "Other codecs keep theirs")
    }

    /// AAC priming as the track's codec delay reaches `Packet.trim`.
    @Test func codecDelayTrimsTheFirstPacket() throws {
        let demuxer = try open(.h264AACMKV)
        demuxer.setEnabledTracks([1])
        let first = try #require(try demuxer.readPacket())
        #expect(first.trackIndex == 1)
        #expect(first.trim == SampleTrim(start: 1024))
    }

    @Test func rotationFromTheProjection() throws {
        #expect(try video(open(.h264Rotate90MKV)).geometry == FrameGeometry(rotation: .clockwise90))
    }

    /// WebM: VP9's format from its first keyframe, the pixel shape from DisplayWidth / DisplayHeight, and Opus.
    @Test func vp9AndOpus() throws {
        let demuxer = try open(.vp9OpusWebM)
        let format = try video(demuxer)
        #expect(format.codec == .vp9)
        #expect(format.profile == 0 && format.bitDepth == 8 && format.chromaFormat == .yuv420)
        #expect(format.color == ColorInfo(primaries: .bt709, transfer: .bt709, matrix: .bt709, range: .limited))
        #expect(format.extradata.first == 1, "vpcC version 1")
        #expect(format.geometry.displaySize(for: format.size) == PixelSize(width: 427, height: 180))

        let opus = try audio(demuxer)
        #expect(opus.codec == .opus && opus.sampleRate == 48_000 && opus.channelLayout.channelCount == 2)
        #expect(!opus.extradata.isEmpty, "OpusHead")
        demuxer.setEnabledTracks([1])
        #expect(try demuxer.readPacket()?.trim.start == 312, "Opus pre-skip")
    }

    /// VP9 has no SEI: HDR10 metadata comes from Matroska's Colour elements.
    @Test func hdr10FromColourElements() throws {
        let format = try video(open(.vp9TenBitHDR10WebM))
        #expect(format.profile == 2 && format.bitDepth == 10)
        #expect(format.color.primaries == .bt2020 && format.color.transfer == .smpte2084)
        #expect(format.hdr == HDRMetadata(
            displayPrimaries: [SIMD2(0.68, 0.32), SIMD2(0.265, 0.69), SIMD2(0.15, 0.06), SIMD2(0.3127, 0.329)],
            displayLuminance: 0.0001...1000,
            maxCLL: 1000,
            maxFALL: 400
        ))
    }

    /// Text subtitle tracks with their languages and default flags; the attached font in `attachments`.
    @Test func subtitleTracksAndAttachedFont() throws {
        let demuxer = try open(.h264SubtitlesMKV)
        let subtitles = demuxer.tracks.compactMap { track -> (Track, SubtitleFormat)? in
            guard case .subtitle(let format) = track.format else { return nil }
            return (track, format)
        }
        #expect(subtitles.map(\.1.codec) == [.ass, .subrip, .webvtt])
        #expect(subtitles.map(\.0.language) == ["eng", "ger", "fre"])
        #expect(subtitles.map(\.0.isDefault) == [true, false, false])
        #expect(subtitles.first.map { String(decoding: $0.1.extradata, as: UTF8.self).hasPrefix("[Script Info]") } == true)
        #expect(demuxer.tracks.last?.format == .other, "The attachment stream")

        let font = try #require(demuxer.attachments.first)
        #expect(demuxer.attachments.count == 1)
        #expect(font.name == "NotoSansLycian-Regular.ttf")
        #expect(font.mimeType == "application/x-truetype-font")
        #expect(font.data.prefix(4) == Data([0, 1, 0, 0]), "TrueType")
    }

    /// Packets after seeking `fixture` with `tracks` enabled to `time`: (track, pts in ms).
    func packets(after time: Double, tracks: Set<Int>) throws -> [(track: Int, ms: Int64)] {
        let demuxer = try open(.h264SubtitlesMKV)
        demuxer.setEnabledTracks(tracks)
        _ = try demuxer.readPacket()
        try demuxer.seek(to: MediaTime(seconds: time), mode: .exact)
        var packets: [(Int, Int64)] = []
        while let packet = try demuxer.readPacket() {
            packets.append((packet.trackIndex, packet.pts.map { $0.converted(to: 1000).value } ?? -1))
        }
        return packets
    }

    /// After a seek, the subtitle blocks still showing at the landing keyframe come again, though they lie in earlier
    /// clusters; audio and video start where the seek without subtitles does (docs/architecture/subtitles.md).
    @Test(arguments: [
        // Keyframe 1.0 s: ASS "Second line" from 0.9 s; WebVTT "Deuxième" starts after it.
        (1.2, [900, 1500], [1100]),
        // Keyframe 0.5 s: ASS "First" from 0.2 s, WebVTT "Premier" from 0.3 s.
        (0.6, [200, 900, 1500], [300, 1100]),
    ])
    func seekResendsTheCoveringSubtitles(_ time: Double, _ ass: [Int64], _ webVTT: [Int64]) throws {
        let packets = try packets(after: time, tracks: [0, 1, 2, 4])
        #expect(packets.filter { $0.track == 2 }.map(\.ms) == ass)
        #expect(packets.filter { $0.track == 4 }.map(\.ms) == webVTT)
        let media = try self.packets(after: time, tracks: [0, 1])
        let kept = packets.filter { $0.track < 2 }
        #expect(kept.count == media.count && zip(kept, media).allSatisfy { $0 == $1 }, "Audio and video as without subtitles")
    }

    /// Without subtitle tracks enabled, a seek reads from the landing keyframe only.
    @Test func noPrerollWithoutSubtitles() throws {
        let packets = try packets(after: 1.2, tracks: [0, 1])
        #expect(packets.first.map { $0.track == 0 && $0.ms == 1000 } == true)
    }

    @Test func seekLandsOnPrecedingKeyframe() throws {
        let demuxer = try open(.h264AACMKV)
        demuxer.setEnabledTracks([0, 1])
        _ = try demuxer.readPacket()
        try demuxer.seek(to: MediaTime(seconds: 1.2), mode: .exact)
        let video = try #require(try demuxer.readPacket())
        #expect(video.trackIndex == 0 && video.isKeyframe && video.pts == MediaTime(seconds: 1))
    }
}
