@testable import FlowFFmpeg
import FlowMedia
import FlowModuleAPI
import FlowTestSupport
import Foundation
import libavcodec
import libavformat
import libavutil
import Synchronization
import Testing

/// docs/architecture/modules.md#ffmpeg: HLS through libavformat's hls demuxer, which opens variant playlists and segments
/// through the `MediaOpener`. `scripts/make-fixtures.sh` cuts `h264-aac.mp4` into 0.5 s segments in `hls/`.
@Suite(.timeLimit(.minutes(1)))
struct HLSTests {
    /// How many sources are alive, and the most at once.
    final class Lives: Sendable {
        let count = Atomic<Int>(0)
        let peak = Atomic<Int>(0)
    }

    /// `data` at `url`, as a network source would read it; counted in `lives` while alive.
    final class URLSource: MediaSource {
        let url: URL
        let data: Data
        let lives: Lives?
        var isSeekable: Bool { true }
        var length: Int64? { Int64(data.count) }

        init(url: URL, data: Data, lives: Lives? = nil) {
            self.url = url
            self.data = data
            self.lives = lives
            if let lives { lives.peak.max(lives.count.add(1, ordering: .relaxed).newValue, ordering: .relaxed) }
        }

        deinit {
            lives?.count.subtract(1, ordering: .relaxed)
        }

        func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int {
            try MemorySource(data: data).read(into: buffer, at: offset)
        }
    }

    /// Opens the fixtures in `hls/` under any base URL, by file name; records the names, and `blocked` stalls until
    /// `cancel()`.
    final class FixtureOpener: MediaOpener {
        let opened = Mutex<[String]>([])
        let lives = Lives()
        let blocked: String?
        let isBlocking = Atomic<Bool>(false)
        /// By name, before the fixtures.
        let playlists: [String: Data]
        private let cancelled = Atomic<Bool>(false)

        init(blocked: String? = nil, playlists: [String: Data] = [:]) {
            self.blocked = blocked
            self.playlists = playlists
        }

        func open(_ url: URL) throws -> any MediaSource {
            let name = url.lastPathComponent
            opened.withLock { $0.append(name) }
            if name == blocked {
                while !cancelled.load(ordering: .acquiring) {
                    isBlocking.store(true, ordering: .releasing)
                    Thread.sleep(forTimeInterval: 0.001)
                }
                throw CancellationError()
            }
            return try URLSource(url: url, data: playlists[name] ?? Fixtures.data("hls/\(name)"), lives: lives)
        }

        func cancel() {
            cancelled.store(true, ordering: .releasing)
        }
    }

    static let base = URL(string: "https://example.com/hls/")!
    /// A local playlist: the hls demuxer seeks to a byte range's start after opening it, which it does not for http.
    static let fileBase = Fixtures.directory.appending(path: "hls/")

    static func playlist(_ name: String, base: URL = base, opener: FixtureOpener = FixtureOpener()) throws -> FFmpegDemuxer {
        let source = try URLSource(url: base.appending(path: name), data: Fixtures.data("hls/\(name)"))
        #expect(FFmpegDemuxerFactory().probe(source) == .certain)
        return try FFmpegDemuxer(source: source, opener: opener)
    }

    static func readAll(_ demuxer: FFmpegDemuxer) throws -> [Packet] {
        demuxer.setEnabledTracks(Set(demuxer.tracks.map(\.index)))
        var packets: [Packet] = []
        while let packet = try demuxer.readPacket() { packets.append(packet) }
        return packets
    }

    /// The one the core plays: the default, else the first.
    static func videoTrack(_ demuxer: FFmpegDemuxer) -> Track? {
        let videos = demuxer.tracks.filter { if case .video = $0.format { true } else { false } }
        return videos.first(where: \.isDefault) ?? videos.first
    }

    @Test(arguments: ["ts.m3u8", "fmp4.m3u8"])
    func vodPlaysFromZero(playlist: String) throws {
        let demuxer = try Self.playlist(playlist)
        #expect(demuxer.isSeekable)
        let video = try #require(Self.videoTrack(demuxer))
        guard case .video(let format) = video.format else { throw UnexpectedTrack() }
        #expect(format.codec == .h264 && format.size == PixelSize(width: 320, height: 180))
        #expect(demuxer.tracks.contains { if case .audio(let audio) = $0.format { audio.codec == .aac } else { false } })
        #expect(video.duration == MediaTime(seconds: 2))

        let packets = try Self.readAll(demuxer)
        let frames = packets.filter { $0.trackIndex == video.index }.compactMap(\.pts).sorted()
        #expect(frames.count == 60)
        let first = try #require(frames.first)
        #expect(first >= .zero && first < MediaTime(seconds: 0.1), "Media time starts at the first packet: \(first.seconds)")
        #expect(frames.last.map { $0 - first } == MediaTime(value: 59, timescale: 30))
    }

    /// The hls demuxer closes a segment's source once read: one is open at a time, not every one read.
    @Test func segmentSourcesClose() throws {
        let opener = FixtureOpener()
        let demuxer = try Self.playlist("ts.m3u8", opener: opener)
        _ = try Self.readAll(demuxer)
        #expect(opener.opened.withLock(\.self) == ["ts0.ts", "ts1.ts", "ts2.ts", "ts3.ts"])
        #expect(opener.lives.peak.load(ordering: .relaxed) == 1)
        #expect(opener.lives.count.load(ordering: .relaxed) <= 1)
    }

    /// Byte ranges that follow each other are read on from one source; the init section, before them, has its own.
    @Test(arguments: [("single-ts.m3u8", ["single.ts"]), ("single-fmp4.m3u8", ["single.mp4", "single.mp4"])], [base, fileBase])
    func consecutiveByteRangesShareASource(playlist: (name: String, opened: [String]), base: URL) throws {
        let opener = FixtureOpener()
        let demuxer = try Self.playlist(playlist.name, base: base, opener: opener)
        _ = try Self.readAll(demuxer)
        #expect(opener.opened.withLock(\.self) == playlist.opened)
        #expect(opener.lives.peak.load(ordering: .relaxed) == 1)
    }

    /// `EXT-X-BYTERANGE`, also of the init section: every frame plays, in order, and a seek lands on its segment's
    /// keyframe; local playlists too, where the hls demuxer seeks to each range's start.
    @Test(arguments: ["single-ts.m3u8", "single-fmp4.m3u8"], [base, fileBase])
    func byteRangesPlayAndSeek(playlist: String, base: URL) throws {
        let demuxer = try Self.playlist(playlist, base: base)
        let video = try #require(Self.videoTrack(demuxer))
        let frames = try Self.readAll(demuxer).filter { $0.trackIndex == video.index }.compactMap(\.pts).sorted()
        #expect(frames.count == 60)
        let first = try #require(frames.first)
        #expect(frames == (0..<60).map { first + MediaTime(value: Int64($0), timescale: 30) })

        let seeking = try Self.playlist(playlist, base: base)
        seeking.setEnabledTracks(Set(seeking.tracks.map(\.index)))
        try seeking.seek(to: MediaTime(seconds: 1.2), mode: .exact)
        var landed: Packet?
        while let packet = try seeking.readPacket() {
            if packet.trackIndex == video.index {
                landed = packet
                break
            }
        }
        #expect(landed?.isKeyframe == true)
        #expect(landed?.pts == first + MediaTime(value: 1, timescale: 1))
    }

    /// A seek lands on the keyframe that starts the segment at or before the target, the first one before it; the end
    /// of the playlist is in the last segment.
    @Test func seeksBySegment() throws {
        let demuxer = try Self.playlist("ts.m3u8")
        let video = try #require(Self.videoTrack(demuxer))
        demuxer.setEnabledTracks(Set(demuxer.tracks.map(\.index)))
        func firstVideo() throws -> Packet {
            while let packet = try demuxer.readPacket() {
                if packet.trackIndex == video.index { return packet }
            }
            throw UnexpectedTrack()
        }
        // B-frames: the first frame shows after the first packet's decode time, where media time starts.
        let start = try #require(firstVideo().pts)
        for (target, segment) in [(1.2, 1.0), (0.3, 0.0), (2.0, 1.5), (0.0, 0.0)] {
            try demuxer.seek(to: MediaTime(seconds: target), mode: .exact)
            let packet = try firstVideo()
            #expect(packet.isKeyframe)
            #expect(packet.pts == start + MediaTime(value: Int64(segment * 2), timescale: 2), "Seek to \(target) landed at \(packet.pts?.seconds ?? -1)")
        }
    }

    /// The core plays the default tracks: the variant with the highest bandwidth's.
    @Test func multivariantPlaylistPlaysTheHighestBandwidth() throws {
        let opener = FixtureOpener()
        let demuxer = try Self.playlist("multivariant.m3u8", opener: opener)
        let videos = demuxer.tracks.filter { if case .video = $0.format { true } else { false } }
        #expect(videos.count == 2)
        let video = try #require(Self.videoTrack(demuxer))
        guard case .video(let format) = video.format else { throw UnexpectedTrack() }
        #expect(format.size == PixelSize(width: 640, height: 360))
        #expect(demuxer.tracks.filter { if case .audio = $0.format { $0.isDefault } else { false } }.count == 1)

        let audio = try #require(demuxer.tracks.first { if case .audio = $0.format { $0.isDefault } else { false } })
        demuxer.setEnabledTracks([video.index, audio.index])
        while try demuxer.readPacket() != nil {}
        // Opening reads each variant's first segment; then only the playing variant's come.
        let opened = opener.opened.withLock(\.self)
        #expect(opened.filter { !$0.hasPrefix("high") } == ["ts.m3u8", "ts0.ts"], "\(opened)")
        #expect(opened.filter { $0.hasPrefix("high") } == ["high.m3u8", "high0.ts", "high1.ts", "high2.ts", "high3.ts"])
    }

    /// `EXT-X-START` in a multivariant playlist opens, and playback still starts at 0.
    @Test func multivariantPlaylistWithAStartPlaysFromZero() throws {
        let text = "#EXTM3U\n#EXT-X-START:TIME-OFFSET=1.0\n#EXT-X-STREAM-INF:BANDWIDTH=200000,RESOLUTION=320x180\nts.m3u8\n"
        let source = URLSource(url: Self.base.appending(path: "start.m3u8"), data: Data(text.utf8))
        let demuxer = try FFmpegDemuxer(source: source, opener: FixtureOpener())
        let video = try #require(Self.videoTrack(demuxer))
        let frames = try Self.readAll(demuxer).filter { $0.trackIndex == video.index }.compactMap(\.pts).sorted()
        #expect(frames.count == 60)
        #expect(try #require(frames.first) < MediaTime(seconds: 0.1))
    }

    /// `ts.m3u8` without `EXT-X-ENDLIST`, of `type`. Loaded again, it is complete. Playback starts at the third segment
    /// from the end, `ts1.ts`.
    static func growingPlaylist(type: String?) throws -> FFmpegDemuxer {
        let complete = try Fixtures.data("hls/ts.m3u8")
        let text = String(decoding: complete, as: UTF8.self)
            .replacing("#EXT-X-PLAYLIST-TYPE:VOD\n", with: type.map { "#EXT-X-PLAYLIST-TYPE:\($0)\n" } ?? "")
            .replacing("#EXT-X-ENDLIST\n", with: "")
        let source = URLSource(url: base.appending(path: "growing.m3u8"), data: Data(text.utf8))
        return try FFmpegDemuxer(source: source, opener: FixtureOpener(playlists: ["growing.m3u8": complete]))
    }

    /// The hls demuxer could seek in the segments a live playlist lists.
    @Test func livePlaylistStartsAtZeroAndDoesNotSeek() throws {
        let demuxer = try Self.growingPlaylist(type: nil)
        #expect(!demuxer.isSeekable)
        let video = try #require(Self.videoTrack(demuxer))
        #expect(video.duration == nil)
        demuxer.setEnabledTracks([video.index])
        let pts = try #require(try demuxer.readPacket()?.pts)
        #expect(pts >= .zero && pts < MediaTime(seconds: 0.1), "\(pts.seconds)")
    }

    /// Time 0 is where playback started, not the segment before; past the last segment, a seek lands in it.
    @Test func eventPlaylistSeeks() throws {
        let demuxer = try Self.growingPlaylist(type: "EVENT")
        #expect(demuxer.isSeekable)
        let video = try #require(Self.videoTrack(demuxer))
        #expect(video.duration == MediaTime(seconds: 2))
        demuxer.setEnabledTracks([video.index])
        let start = try #require(try demuxer.readPacket()?.pts)
        for (target, segment) in [(0.0, 0.0), (0.7, 0.5), (1.9, 1.0), (2.0, 1.0)] {
            try demuxer.seek(to: MediaTime(seconds: target), mode: .exact)
            let packet = try #require(try demuxer.readPacket())
            #expect(packet.isKeyframe)
            #expect(packet.pts == start + MediaTime(value: Int64(segment * 2), timescale: 2), "Seek to \(target) landed at \(packet.pts?.seconds ?? -1)")
        }
    }

    /// The hls demuxer counts from the earliest packet of the first segment: audio here, read after the first video
    /// packet, where media time starts. A seek to the end stays in the playlist, past which the demuxer fails.
    @Test func timelineSeeksWithinThePlaylist() throws {
        let format = try #require(avformat_alloc_context())
        defer { avformat_free_context(format) }
        let stream = try #require(avformat_new_stream(format, nil))
        let base = AVRational(num: 1, den: 90_000)
        (stream.pointee.time_base, stream.pointee.start_time, format.pointee.duration) = (base, 128_000, 2_000_000)
        var timeline = HLSTimeline()
        var packet = AVPacket()
        (packet.pts, packet.dts) = (132_000, 132_000)
        timeline.place(&packet, stream: 0, timeBases: [base])
        #expect(packet.pts == 0)
        #expect(timeline.timestamp(MediaTime(seconds: 1), stream: 0, in: format) == 222_000)
        #expect(timeline.timestamp(MediaTime(seconds: 2), stream: 0, in: format) == 128_000 + 180_000 - 1)
    }

    /// WebVTT renditions are not subtitle tracks: the hls demuxer ignores `X-TIMESTAMP-MAP`. It drops these cues, whose
    /// times are before the segments' clock starts (1.4 s). The playlist still opens.
    @Test func subtitleRenditionsAreNotTracks() throws {
        let demuxer = try Self.playlist("multivariant-subtitles.m3u8")
        #expect(!demuxer.tracks.contains { if case .subtitle = $0.format { true } else { false } })
        #expect(try Self.readAll(demuxer).count { $0.trackIndex == Self.videoTrack(demuxer)?.index } == 60)
    }

    /// A remote playlist cannot make Flow read local files.
    @Test func remotePlaylistOpensNoFiles() throws {
        let segment = try Fixtures.url("hls/ts0.ts").absoluteString
        let text = "#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:0.5,\n\(segment)\n#EXT-X-ENDLIST\n"
        let source = URLSource(url: Self.base.appending(path: "local.m3u8"), data: Data(text.utf8))
        let opener = FixtureOpener()
        #expect(throws: FFmpegError.self) { try FFmpegDemuxer(source: source, opener: opener) }
        #expect(opener.opened.withLock(\.self).isEmpty)
    }

    /// docs/architecture/engine.md#interruption: `cancel()` interrupts a segment whose server never answers.
    @Test func cancelInterruptsASegmentOpen() async throws {
        let opener = FixtureOpener(blocked: "ts2.ts")
        let demuxer = try Self.playlist("ts.m3u8", opener: opener)
        demuxer.setEnabledTracks(Set(demuxer.tracks.map(\.index)))
        let target = CancelTarget(source: URLSource(url: Self.base, data: Data()), demuxer: demuxer)
        let canceller = Task.detached {
            while !opener.isBlocking.load(ordering: .acquiring) { try await Task.sleep(for: .milliseconds(1)) }
            target.demuxer.cancel()
        }
        let error = #expect(throws: FFmpegError.self) { while try demuxer.readPacket() != nil {} }
        #expect(error == .cancelled)
        try await canceller.value
    }
}
