@_spi(Benchmark) @testable import FlowFFmpeg
import FlowMedia
import FlowModuleAPI
import FlowTestSupport
import Foundation
import Testing

/// Text subtitle tracks of `h264-movtext.mp4` and `h264-subtitles.mkv` through `FFmpegDemuxer` and
/// `FFmpegSubtitleDecoder`.
struct SubtitleDecoderTests {
    func open() throws -> FFmpegDemuxer {
        try FFmpegDemuxer(source: Fixture.h264MovText.source(), opener: NoMediaOpener())
    }

    func format(_ track: Track) throws -> SubtitleFormat {
        guard case .subtitle(let format) = track.format else { throw UnexpectedTrack() }
        return format
    }

    /// Text of an ASS event line: after the eight fields before it.
    func text(_ event: SubtitleEvent) -> String? {
        guard case .ass(let event) = event else { return nil }
        return event.line.split(separator: ",", maxSplits: 8, omittingEmptySubsequences: false).last.map(String.init)
    }

    /// Decodes every packet of `track` to the end.
    func decodeAll(_ demuxer: FFmpegDemuxer, track: Int, decoder: FFmpegSubtitleDecoder) throws -> [SubtitleEvent] {
        var events: [SubtitleEvent] = []
        while let packet = try demuxer.readPacket() {
            guard packet.trackIndex == track else { continue }
            try decoder.decode(packet, into: &events)
        }
        return events
    }

    @Test func tracksAreSubtitles() throws {
        let demuxer = try open()
        #expect(demuxer.tracks.count == 4)
        #expect(demuxer.attachments.isEmpty)
        let english = try format(demuxer.tracks[2])
        #expect(english.codec == .movText)
        #expect(!english.extradata.isEmpty, "tx3g sample description")
        #expect(demuxer.tracks[2].isDefault)
        #expect(demuxer.tracks[2].language == "eng")
        #expect(try format(demuxer.tracks[3]).codec == .movText)
        #expect(!demuxer.tracks[3].isDefault)
        #expect(demuxer.tracks[3].language == "ger")
        #expect(demuxer.tracks.allSatisfy { $0.title == nil }, "Handler names are not titles")
    }

    /// MP4 keeps a track's title in its `name` box.
    @Test func titleFromTheNameBox() throws {
        let demuxer = try FFmpegDemuxer(source: Fixture.h264MovTextTitled.source(), opener: NoMediaOpener())
        #expect(demuxer.tracks.map(\.title) == [nil, nil, "SDH", nil])
    }

    @Test func supportsTextSubtitlesOnly() {
        let factory = FFmpegSubtitleDecoderFactory()
        #expect(factory.support(for: SubtitleFormat(codec: .movText)) == .software)
        #expect(factory.support(for: SubtitleFormat(codec: .pgs)) == .none(reason: "no hdmv_pgs_subtitle decoder"))
        for codec in [CodecID.ass, .subrip, .webvtt] {
            #expect(factory.support(for: SubtitleFormat(codec: codec)) == .software, "\(codec)")
        }
        #expect(
            FFmpegAudioDecoderFactory().support(for: AudioFormat(codec: .movText, sampleRate: 48_000, channelLayout: .stereo))
                == .none(reason: "no mov_text decoder")
        )
    }

    @Test func decodesCuesToASSEvents() throws {
        let demuxer = try open()
        demuxer.setEnabledTracks([2])
        let decoder = try FFmpegSubtitleDecoder(format: format(demuxer.tracks[2]))
        #expect(decoder.kind == .ass)
        #expect(decoder.assHeader?.hasPrefix("[Script Info]") == true)
        #expect(decoder.assHeader?.contains("[V4+ Styles]") == true)

        // Gaps between cues are empty samples, which decode to nothing.
        let events = try decodeAll(demuxer, track: 2, decoder: decoder)
        #expect(events.compactMap(text) == ["First", "Second line", "Third"])
        #expect(events.map(\.pts) == [0.2, 0.9, 1.5].map { MediaTime(seconds: $0) })
        #expect(events.map(\.duration) == [0.4, 0.4, 0.4].map { MediaTime(seconds: $0) })
    }

    struct MatroskaCase: Sendable, CustomTestStringConvertible {
        var track: Int
        var texts: [String]
        var times: [(start: Double, duration: Double)]

        var testDescription: String { "track \(track)" }
    }

    /// ASS, SRT, and WebVTT in Matroska: one event per block, timed by the block. ASS lines keep their override tags;
    /// SRT and WebVTT get FFmpeg's default ASS header.
    @Test(arguments: [
        MatroskaCase(track: 2, texts: ["First", "{\\i1}Second{\\i0} line", "Third"], times: [(0.2, 0.4), (0.9, 0.4), (1.5, 0.4)]),
        MatroskaCase(track: 3, texts: ["Erste", "Zweite"], times: [(0, 1), (1, 1)]),
        MatroskaCase(track: 4, texts: ["Premier", "Deuxième"], times: [(0.3, 0.5), (1.1, 0.5)]),
    ])
    func decodesMatroskaTextSubtitles(_ testCase: MatroskaCase) throws {
        let demuxer = try FFmpegDemuxer(source: Fixture.h264SubtitlesMKV.source(), opener: NoMediaOpener())
        demuxer.setEnabledTracks([testCase.track])
        let decoder = try FFmpegSubtitleDecoder(format: format(demuxer.tracks[testCase.track]))
        #expect(decoder.kind == .ass)
        let header = try #require(decoder.assHeader)
        #expect(header.hasPrefix("[Script Info]") && header.contains("[V4+ Styles]"))
        #expect(header.contains("Noto Sans Lycian") == (testCase.track == 2), "The ASS track's CodecPrivate is its header")

        let events = try decodeAll(demuxer, track: testCase.track, decoder: decoder)
        #expect(events.compactMap(text) == testCase.texts)
        #expect(events.map(\.pts) == testCase.times.map { MediaTime(seconds: $0.start) })
        #expect(events.map(\.duration) == testCase.times.map { MediaTime(seconds: $0.duration) })
    }

    /// A seek lands on the cue covering the target, so it decodes again; enabling a track later (switching) works too.
    @Test func seekResendsTheCoveringCue() throws {
        let demuxer = try open()
        demuxer.setEnabledTracks([0])
        _ = try demuxer.readPacket()
        demuxer.setEnabledTracks([0, 3])
        let decoder = try FFmpegSubtitleDecoder(format: format(demuxer.tracks[3]))
        try demuxer.seek(to: MediaTime(seconds: 1.5), mode: .keyframe)
        decoder.flush()
        var texts: [String] = []
        while let packet = try demuxer.readPacket() {
            guard packet.trackIndex == 3 else { continue }
            var events: [SubtitleEvent] = []
            try decoder.decode(packet, into: &events)
            texts += events.compactMap(text)
        }
        #expect(texts == ["Zweite"])
    }
}
