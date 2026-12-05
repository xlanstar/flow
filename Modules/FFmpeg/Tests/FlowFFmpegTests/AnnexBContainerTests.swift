@testable import FlowFFmpeg
import FlowMedia
import FlowModuleAPI
import FlowTestSupport
import Testing

/// MPEG-TS, M2TS, AVI, and FLV through `FFmpegDemuxer` (docs/architecture/modules.md#ffmpeg).
struct AnnexBContainerTests {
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

    /// The record made from the stream's parameter sets maps as MP4's does: same profile, color, and HDR10 metadata.
    @Test(arguments: [
        (Fixture.h264AACTS, Fixture.h264AAC), (.h264MP3AVI, .h264AAC), (.h264AACFLV, .h264AAC), (.hevc10HDR10M2TS, .hevc10HDR10),
    ])
    func recordFromTheStream(_ fixture: Fixture, _ mp4: Fixture) throws {
        var format = try video(open(fixture))
        var reference = try video(open(mp4))
        #expect(format.extradata.first == 1, "configurationVersion 1")
        #expect(ParameterSets(codec: format.codec, extradata: format.extradata) != nil)
        (format.extradata, format.codecTag, reference.extradata, reference.codecTag) = ([], nil, [], nil)
        #expect(format == reference)
    }

    /// Every video packet is whole 4-byte length-prefixed units, as the record says.
    @Test(arguments: [Fixture.h264AACTS, .h264MP3AVI, .h264AACFLV, .hevc10HDR10M2TS])
    func packetsAreLengthPrefixed(_ fixture: Fixture) throws {
        let demuxer = try open(fixture)
        demuxer.setEnabledTracks([0])
        var count = 0
        var keyframes = 0
        while let packet = try demuxer.readPacket() {
            let units = Array(LengthPrefixedUnits(packet.bytes))
            #expect(!units.isEmpty && units.last?.upperBound == packet.bytes.count)
            count += 1
            keyframes += packet.isKeyframe ? 1 : 0
        }
        #expect(count == 60)
        #expect(keyframes == 4, "GOP 15")
    }

    /// AAC in ADTS has no sample rate or channels before a frame is decoded. FFmpeg's M2TS muxer writes it as a private
    /// stream (type 0x06), which libavformat identifies by probing the content.
    @Test(arguments: [Fixture.h264AACTS, .h264AACM2TS])
    func aacFromTheFirstFrame(_ fixture: Fixture) throws {
        let aac = try audio(open(fixture))
        #expect(aac.codec == .aac && aac.sampleRate == 48_000 && aac.channelLayout.channelCount == 2)
    }

    /// LATM (stream type 0x11), as in DVB and ISDB-Tb broadcasts: no loas demuxer, so libavformat names it `aac_latm`;
    /// decoding the first frame gives the rest.
    @Test func latmFromTheFirstFrame() throws {
        let latm = try audio(open(.h264AACLATMTS))
        #expect(latm.codec == CodecID("aac_latm") && latm.codecTag == 0x11)
        #expect(latm.sampleRate == 48_000 && latm.channelLayout.channelCount == 2)
    }

    /// A private stream no probe identifies stays `.other`, and the file still opens.
    @Test func unidentifiedPrivateStreamStaysOther() throws {
        let demuxer = try open(.h264PrivateDataM2TS)
        #expect(demuxer.tracks.count == 2)
        #expect(try video(demuxer).codec == .h264)
        #expect(demuxer.tracks.last?.format == .other)
    }

    /// Only MPEG-TS waits for a `BIN_DATA` stream's first packet: an MP4 chapter track never returns one, so opening
    /// reads no packets ahead.
    @Test func chapterTrackReadsNoPacketsAhead() throws {
        let demuxer = try open(.h264Chapters)
        #expect(demuxer.tracks.count == 3)
        #expect(demuxer.tracks.last?.format == .other)
        #expect(demuxer.ahead.isEmpty)
    }

    @Test func mp3InAVI() throws {
        let mp3 = try audio(open(.h264MP3AVI))
        #expect(mp3.codec == .mp3 && mp3.sampleRate == 48_000 && mp3.channelLayout.channelCount == 2)
    }

    /// MPEG-TS has no size or frame rate in its header; they come from the first keyframe.
    @Test func mpeg2FromTheFirstKeyframe() throws {
        var format = try video(open(.mpeg2TS))
        var reference = try video(open(.mpeg2MKV))
        #expect(format.chromaFormat == .yuv420 && format.size == PixelSize(width: 320, height: 180))
        #expect(format.frameRate == FrameRate(30))
        (format.codecTag, format.extradata, reference.extradata) = (nil, [], [])
        #expect(format == reference)
    }

    /// FFmpeg's MPEG-TS muxer packs several ADTS or LATM frames into one PES, which times only the first: every frame is
    /// timed, each starting where the previous ended, also after a seek.
    @Test(arguments: [Fixture.h264AACTS, .h264AACM2TS, .h264AACDiscontinuityTS, .h264AACLATMTS])
    func aacFramesOfAPESAreTimed(_ fixture: Fixture) throws {
        let demuxer = try open(fixture)
        demuxer.setEnabledTracks([1])
        var audio: [Packet] = []
        while let packet = try demuxer.readPacket() { audio.append(packet) }
        #expect(audio.allSatisfy { $0.pts != nil && $0.duration == MediaTime(value: 1024, timescale: 48_000) })
        let jumps = zip(audio, audio.dropFirst()).filter { previous, next in
            guard let start = previous.pts, let duration = previous.duration else { return true }
            return next.pts != start + duration
        }
        // The discontinuous clip's two restarted segments.
        #expect(jumps.count == (fixture == .h264AACDiscontinuityTS ? 2 : 0))

        try demuxer.seek(to: MediaTime(seconds: 1), mode: .keyframe)
        var resumed: [Packet] = []
        while let packet = try demuxer.readPacket() { resumed.append(packet) }
        let landing = try #require(resumed.first?.pts)
        #expect(landing <= MediaTime(seconds: 1) && landing > MediaTime(seconds: 0.5))
        #expect(resumed.allSatisfy { $0.pts != nil })
    }

    /// MPEG-TS starts at 1.4 s, audio (with AAC priming) before video; the duration comes from the last packets.
    @Test(arguments: [Fixture.h264AACTS, .hevc10HDR10M2TS])
    func timesStartAtTheEarliestPacket(_ fixture: Fixture) throws {
        let demuxer = try open(fixture)
        for track in demuxer.tracks {
            #expect(try abs(#require(track.duration).seconds - (fixture == .h264AACTS ? 2.021 : 2)) < 0.01)
        }
        var first: [Int: MediaTime] = [:]
        while let packet = try demuxer.readPacket(), first.count < demuxer.tracks.count {
            if first[packet.trackIndex] == nil { first[packet.trackIndex] = packet.pts }
        }
        let start = try #require(first.values.min())
        #expect(start >= MediaTime(value: 0, timescale: 1) && start < MediaTime(seconds: 0.03))
    }

    /// MPEG-TS has no index: the demuxer searches by file position, and goes back to the keyframe at or before the
    /// target (GOP 15, so 1.0 s for 1.2 s). FLV has none either; libavformat indexes it while reading.
    @Test(arguments: [Fixture.h264AACTS, .hevc10HDR10M2TS])
    func seekLandsOnThePrecedingKeyframe(_ fixture: Fixture) throws {
        let demuxer = try open(fixture)
        demuxer.setEnabledTracks([0])
        for target in [1.2, 0.3, 1.9] {
            try demuxer.seek(to: MediaTime(seconds: target), mode: .keyframe)
            let packet = try #require(try demuxer.readPacket())
            let pts = try #require(packet.pts).seconds
            #expect(packet.isKeyframe && pts <= target && pts > target - 0.5)
            #expect(Array(LengthPrefixedUnits(packet.bytes)).last?.upperBound == packet.bytes.count)
        }
    }

    /// Each segment of the clip is the first shifted by one amount, video and audio alike: media time runs on across
    /// the restarted clock and the 33-bit wrap (in the third segment), and audio stays in sync. The duration spans all.
    @Test func discontinuitiesContinueTheTimeline() throws {
        let demuxer = try open(.h264AACDiscontinuityTS)
        var video: [MediaTime] = []
        var audio: [MediaTime] = []
        while let packet = try demuxer.readPacket() {
            guard let pts = packet.pts else { continue }
            if packet.trackIndex == 0 { video.append(pts) } else { audio.append(pts) }
        }
        try #require(video.count == 180 && audio.count % 3 == 0)
        let (videoCount, audioCount) = (video.count / 3, audio.count / 3)
        for segment in 1..<3 {
            let shift = video[segment * videoCount] - video[0]
            #expect((0..<videoCount).allSatisfy { video[segment * videoCount + $0] - video[$0] == shift })
            #expect((0..<audioCount).allSatisfy { audio[segment * audioCount + $0] - audio[$0] == shift })
            let before = try #require(video[..<(segment * videoCount)].max())
            #expect(try before < #require(video[(segment * videoCount)...].min()))
        }
        #expect(zip(audio, audio.dropFirst()).allSatisfy { $0 < $1 && ($1 - $0).seconds < 0.3 })
        let end = try #require(video.max()).seconds + 1.0 / 30
        #expect(try demuxer.tracks.allSatisfy { try abs(#require($0.duration).seconds - end) < 0.001 })
    }

    /// Seeks land on the keyframe at or before the target, as read in order: before and after the restart, in the gap
    /// between segments (2.04 s), and around the wrap (4.66 s).
    @Test(arguments: [0.3, 1.9, 2.04, 2.6, 3.9, 4.3, 4.66, 5.2, 6.0])
    func seekAcrossDiscontinuities(_ target: Double) throws {
        let demuxer = try open(.h264AACDiscontinuityTS)
        var keyframes: [MediaTime] = []
        while let packet = try demuxer.readPacket() {
            if packet.trackIndex == 0, packet.isKeyframe, let pts = packet.pts { keyframes.append(pts) }
        }
        try demuxer.seek(to: MediaTime(seconds: target), mode: .keyframe)
        let packet = try #require(try demuxer.readPacket())
        #expect(packet.trackIndex == 0 && packet.isKeyframe)
        #expect(packet.pts == keyframes.last { $0 <= MediaTime(seconds: target) })
        let audio = try #require(try demuxer.readAhead(limit: 64) { $0.trackIndex == 1 && $0.pts != nil }?.pts)
        #expect(try abs((audio - #require(packet.pts)).seconds) < 0.5)
    }
}
