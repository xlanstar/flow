@testable import FlowFFmpeg
import FlowMedia
import FlowModuleAPI
import FlowTestSupport
import Foundation
import Synchronization
import Testing

/// docs/architecture/modules.md#ffmpeg: HLS through libavformat's hls demuxer, which opens variant playlists and segments
/// through the `MediaOpener`. `scripts/make-fixtures.sh` cuts `h264-aac.mp4` into 0.5 s segments in `hls/`.
@Suite(.timeLimit(.minutes(1)))
struct HLSTests {
    /// `data` at `url`, as a network source would read it.
    struct URLSource: MediaSource {
        let url: URL
        let data: Data
        var isSeekable: Bool { true }
        var length: Int64? { Int64(data.count) }

        func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int {
            try MemorySource(data: data).read(into: buffer, at: offset)
        }
    }

    /// Opens the fixtures in `hls/` under any base URL, by file name; records the names, and `blocked` stalls until
    /// `cancel()`.
    final class FixtureOpener: MediaOpener {
        let opened = Mutex<[String]>([])
        let blocked: String?
        let isBlocking = Atomic<Bool>(false)
        private let cancelled = Atomic<Bool>(false)

        init(blocked: String? = nil) {
            self.blocked = blocked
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
            return try URLSource(url: url, data: Fixtures.data("hls/\(name)"))
        }

        func cancel() {
            cancelled.store(true, ordering: .releasing)
        }
    }

    static let base = URL(string: "https://example.com/hls/")!

    static func playlist(_ name: String, opener: FixtureOpener = FixtureOpener()) throws -> FFmpegDemuxer {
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

    /// WebVTT renditions are not subtitle tracks: the hls demuxer returns none of their cues. The playlist still opens.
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

    /// docs/architecture/engine.md#中斷: `cancel()` interrupts a segment whose server never answers.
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
