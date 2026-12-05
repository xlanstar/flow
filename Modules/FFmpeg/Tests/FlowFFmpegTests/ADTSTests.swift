@testable import FlowFFmpeg
import FlowMedia
import FlowModuleAPI
import FlowTestSupport
import Foundation
import Testing

/// Raw ADTS AAC files (docs/architecture/modules.md#ffmpeg): libavformat leaves their packets untimed, so
/// `ADTSTimeline` times them, estimates the duration, and indexes frames for seeks.
struct ADTSTests {
    /// AAC LC 48 kHz (1024 samples a frame) and HE-AAC VBR, whose headers give the 24 kHz core.
    static let fixtures = [(Fixture.aacAudioOnly, 1024.0 / 48_000), (.aacHEVBR, 1024.0 / 24_000)]

    func open(_ data: Data) throws -> any Demuxer {
        try FFmpegDemuxerFactory().make(MemorySource(data: data, name: "clip.aac"), opener: NoMediaOpener())
    }

    func readAll(_ demuxer: any Demuxer) throws -> [Packet] {
        var packets: [Packet] = []
        while let packet = try demuxer.readPacket() { packets.append(packet) }
        return packets
    }

    /// The fixture repeated: ADTS frames concatenate, so the copies play on, past what opening reads ahead.
    func repeated(_ fixture: Fixture, _ count: Int) throws -> Data {
        let data = try fixture.data()
        return (0..<count).reduce(into: Data()) { result, _ in result += data }
    }

    /// An ID3v2 tag of `size` bytes in all, padding after the header, as libavformat skips before the first frame.
    func id3(size: Int) -> Data {
        let body = size - 10
        let syncsafe = [21, 14, 7, 0].map { UInt8(body >> $0 & 0x7F) }
        return Data("ID3".utf8) + Data([4, 0, 0]) + Data(syncsafe) + Data(count: body)
    }

    // MARK: ADTSTimeline

    /// A frame's raw data blocks of 1024 samples at the header's rate; not an ADTS frame without the sync word.
    @Test(arguments: [(UInt8(0x4C), UInt8(0), 1024.0 / 48_000), (UInt8(0x58), UInt8(0), 1024.0 / 24_000), (UInt8(0x50), UInt8(2), 3072.0 / 44_100)])
    func frameLengthFromTheHeader(_ rateByte: UInt8, _ blocks: UInt8, _ seconds: Double) throws {
        let header: [UInt8] = [0xFF, 0xF1, rateByte, 0x80, 0x10, 0x1F, 0xFC | blocks]
        let length = try #require(header.withUnsafeBytes { ADTSTimeline.length(of: $0) })
        #expect(MediaTime(value: length, timescale: ADTSTimeline.timescale) == MediaTime(seconds: seconds, timescale: ADTSTimeline.timescale))
        #expect([0xFF, 0x01, 0x4C, 0x80, 0x10, 0x1F, 0xFC].withUnsafeBytes { ADTSTimeline.length(of: $0) } == nil)
        #expect([0xFF, 0xF1, 0x7C, 0x80, 0x10, 0x1F, 0xFC].withUnsafeBytes { ADTSTimeline.length(of: $0) } == nil, "Rate index 15")
    }

    /// Frames are indexed a second apart; a seek starts from the last entry at or before the target, and placing again
    /// from it neither duplicates nor reorders entries.
    @Test func indexesFramesASecondApart() {
        var timeline = ADTSTimeline(start: 100)
        let frame: [UInt8] = [0xFF, 0xF1, 0x4C, 0x80, 0x10, 0x1F, 0xFC] + Array(repeating: 0, count: 93)
        func place(_ count: Int) {
            for _ in 0..<count {
                frame.withUnsafeBytes { _ = timeline.place($0, at: timeline.endPosition) }
            }
        }
        // 1024 / 48000 s a frame: 47 frames reach a second.
        place(100)
        let frames: [Int64] = [0, 47, 94]
        #expect(timeline.entries.map(\.position) == frames.map { 100 + $0 * 100 })
        #expect(timeline.entries.map(\.time) == frames.map { $0 * 1024 * Int64(ADTSTimeline.timescale) / 48_000 })
        #expect(timeline.entry(atOrBefore: MediaTime(seconds: 1.5)) == timeline.entries[1])
        #expect(timeline.entry(atOrBefore: MediaTime(seconds: -1)) == timeline.entries[0])
        #expect(timeline.entry(atOrBefore: MediaTime(seconds: 60)) == timeline.entries[2])

        timeline.restart(at: timeline.entries[1])
        let placed = frame.withUnsafeBytes { timeline.place($0, at: timeline.endPosition) }
        #expect(placed?.pts == MediaTime(value: timeline.entries[1].time, timescale: ADTSTimeline.timescale))
        place(99)
        #expect(timeline.entries.count == 4, "One more second past the last entry")
        #expect(timeline.entries.map(\.position) == timeline.entries.map(\.position).sorted())
    }

    /// Exact when the frames read reach the end; otherwise the time read scaled by the bytes left.
    @Test func durationFromTheBitRate() {
        var timeline = ADTSTimeline(start: 1000)
        let frame: [UInt8] = [0xFF, 0xF1, 0x4C, 0x80, 0x10, 0x1F, 0xFC] + Array(repeating: 0, count: 93)
        for _ in 0..<375 {
            frame.withUnsafeBytes { _ = timeline.place($0, at: timeline.endPosition) }
        }
        #expect(timeline.duration(size: 38_500, readToEnd: true) == MediaTime(seconds: 8))
        #expect(timeline.duration(size: 76_000, readToEnd: false) == MediaTime(seconds: 16))
        #expect(ADTSTimeline(start: 0).duration(size: 1000, readToEnd: true) == nil, "Nothing read")
    }

    /// MPEG-TS: an untimed frame starts where the last ended; a seek forgets that until a timed frame.
    @Test func continuationTimesFramesAfterTheFirst() {
        var continuation = AACContinuation(.adts)
        let frame: [UInt8] = [0xFF, 0xF1, 0x4C, 0x80, 0x10, 0x1F, 0xFC]
        let length = MediaTime(value: 1024, timescale: 48_000)
        let start = MediaTime(value: 126_000, timescale: 90_000)
        frame.withUnsafeBytes { bytes in
            #expect(continuation.place(bytes, pts: nil)?.pts == nil, "Nothing timed yet")
            #expect(continuation.place(bytes, pts: start)?.pts == start)
            #expect(continuation.place(bytes, pts: nil)?.pts == start + length)
            #expect(continuation.place(bytes, pts: nil)?.duration == length)
            continuation.reset()
            #expect(continuation.place(bytes, pts: nil)?.pts == nil)
        }
        #expect([0x21, 0x10, 0x04].withUnsafeBytes { continuation.place($0, pts: start) } == nil, "Not ADTS")
    }

    // MARK: Demuxer

    /// Every packet starts where the previous one ends, from 0, and the duration is where the last one ends.
    @Test(arguments: fixtures)
    func packetsAreTimed(_ fixture: Fixture, frameSeconds: Double) throws {
        let demuxer = try open(fixture.data())
        let track = try #require(demuxer.tracks.first)
        guard case .audio(let audio) = track.format else { throw UnexpectedTrack() }
        #expect(demuxer.tracks.count == 1 && audio.codec == .aac && audio.sampleRate == 48_000 && audio.channelCount == 2)
        let packets = try readAll(demuxer)
        var next = MediaTime.zero
        for packet in packets {
            #expect(packet.pts == next && packet.dts == next && packet.isKeyframe)
            let duration = try #require(packet.duration)
            #expect(abs(duration.seconds - frameSeconds) < 1e-9)
            next += duration
        }
        #expect(track.duration == next, "The whole file is read ahead while opening")
        #expect(abs(next.seconds - 2) < 0.2)
    }

    /// Past what opening reads ahead, the duration comes from the bit rate; even VBR is close. An ID3v2 tag before
    /// the first frame counts for neither.
    @Test(arguments: [(Fixture.aacAudioOnly, 5), (.aacHEVBR, 8)])
    func durationEstimate(_ fixture: Fixture, copies: Int) throws {
        let data = try repeated(fixture, copies)
        let actual = try #require(readAll(open(data)).last.flatMap { packet in packet.pts.map { $0 + (packet.duration ?? .zero) } })
        #expect(try readAll(open(data)).count > FFmpegDemuxer.readAheadLimit)
        let estimate = try #require(open(data).tracks.first?.duration)
        #expect(abs(estimate.seconds - actual.seconds) / actual.seconds < 0.03, "estimate \(estimate), actual \(actual)")

        let tagged = id3(size: 1024) + data
        #expect(FFmpegDemuxerFactory().probe(MemorySource(data: tagged, name: "clip.aac")) > .fileExtension)
        let demuxer = try open(tagged)
        #expect(demuxer.tracks.first?.duration == estimate)
        #expect(try demuxer.readPacket()?.pts == .zero)
    }

    /// A seek lands on the frame that covers the target, the same bytes and time as reading through, also past the
    /// frames indexed so far, and reading continues timed from there.
    @Test(arguments: [Fixture.aacAudioOnly, .aacHEVBR])
    func seekLandsOnTheCoveringFrame(_ fixture: Fixture) throws {
        let data = try repeated(fixture, 5)
        let reference = try readAll(open(data))
        let end = try #require(reference.last.flatMap { packet in packet.pts.map { $0 + (packet.duration ?? .zero) } })
        for seconds in [9.5, 0.0, 4.98, 1.234, end.seconds - 0.001, 7.0] {
            let demuxer = try open(data)
            for target in [seconds, 2.5] {
                let time = MediaTime(seconds: target)
                try demuxer.seek(to: time, mode: .exact)
                let landing = try #require(try demuxer.readPacket(), "target \(target)")
                let index = try #require(reference.firstIndex { $0.pts == landing.pts }, "target \(target)")
                let covering = reference[index]
                #expect(try #require(covering.pts) <= time && time < #require(covering.pts) + #require(covering.duration), "target \(target)")
                #expect(Data(landing.bytes) == Data(covering.bytes))
                let next = try demuxer.readPacket()
                if index + 1 < reference.count {
                    #expect(next?.pts == reference[index + 1].pts && next.map { Data($0.bytes) } == Data(reference[index + 1].bytes))
                } else {
                    #expect(next == nil)
                }
            }
        }
    }

    /// Past the end, a seek reads to the end.
    @Test func seekPastTheEndReachesEOF() throws {
        let demuxer = try open(Fixture.aacAudioOnly.data())
        try demuxer.seek(to: MediaTime(seconds: 30), mode: .keyframe)
        #expect(try demuxer.readPacket() == nil)
        try demuxer.seek(to: .zero, mode: .keyframe)
        #expect(try demuxer.readPacket()?.pts == .zero)
    }
}
