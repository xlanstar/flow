import FlowController
import FlowEngine
import FlowMedia
import FlowModuleAPI
import FlowModuleHost
import FlowNetwork
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import Testing

/// HLS end to end (PLAY-05): FFmpeg's hls demuxer opens playlists and segments through `FlowNetwork`, served by a
/// loopback server from `scripts/make-fixtures.sh`'s `hls/` (h264-aac.mp4 in 0.5 s segments).
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct HLSTests {
    static let names = [
        "multivariant.m3u8", "ts.m3u8", "high.m3u8", "fmp4.m3u8", "fmp4-init.mp4", "single-ts.m3u8", "single.ts",
        "single-fmp4.m3u8", "single.mp4",
    ] + (0..<4).flatMap { ["ts\($0).ts", "high\($0).ts", "fmp4\($0).m4s"] }

    func serving() throws -> LoopbackHTTPServer {
        try LoopbackHTTPServer(files: Dictionary(uniqueKeysWithValues: Self.names.map { try ("/hls/\($0)", Fixtures.data("hls/\($0)")) }))
    }

    func load(_ server: LoopbackHTTPServer, _ name: String) async throws -> Harness {
        let harness = Harness(modules: [ModuleEntry(NetworkModule.self)])
        try await harness.session.attach(PresentationSurface(NSObject()))
        try await harness.player.execute(.load, LoadRequest(server.url("hls/\(name)")))
        return harness
    }

    /// A live playlist of the segments `range`, without `#EXT-X-ENDLIST` unless `ended`.
    static func livePlaylist(_ range: Range<Int>, ended: Bool = false) -> Data {
        var text = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:1\n#EXT-X-MEDIA-SEQUENCE:\(range.lowerBound)\n"
        for index in range { text += "#EXTINF:0.5,\nts\(index).ts\n" }
        if ended { text += "#EXT-X-ENDLIST\n" }
        return Data(text.utf8)
    }

    /// A multivariant playlist plays its highest-bandwidth variant from the start, seeks, and ends.
    @Test func playsAndSeeksAMultivariantPlaylist() async throws {
        let server = try serving()
        defer { server.stop() }
        let harness = try await load(server, "multivariant.m3u8")
        #expect(harness.session.activeComponents.demuxer == "ffmpeg")
        #expect(harness.player.value(of: .playbackDuration) == MediaTime(seconds: 2))
        #expect(harness.player.value(of: .playbackSeekable))
        #expect(harness.player.value(of: .videoDisplaySize) == PixelSize(width: 640, height: 360))
        #expect(harness.player.value(of: .playbackTracks).count { $0.kind == .video } == 2)
        #expect(await harness.wait { harness.session.state == .playing && harness.position > 0.3 })
        let requested = server.requests.count

        let generation = harness.rendered.last?.generation
        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 1.5), mode: .exact))
        #expect(await harness.waitForRestart(after: generation))
        let seekGeneration = try #require(harness.rendered.last?.generation)
        #expect(harness.rendered.first { $0.generation == seekGeneration }?.pts == MediaTime(seconds: 1.5))
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(harness.events.last == .endFile(.endOfFile))
        #expect(harness.rendered.last?.size == PixelSize(width: 640, height: 360))
        let later = server.requests.dropFirst(requested).map(\.path)
        #expect(later.allSatisfy { $0.hasPrefix("/hls/high") }, "Only the variant playing: \(later)")
        await harness.session.shutdown()
    }

    /// `EXT-X-BYTERANGE` into one file, the init section too: plays from the start, seeks, and ends.
    @Test(arguments: ["single-ts.m3u8", "single-fmp4.m3u8"])
    func playsAndSeeksByteRanges(playlist: String) async throws {
        let server = try serving()
        defer { server.stop() }
        let harness = try await load(server, playlist)
        #expect(await harness.wait { harness.session.state == .playing && harness.position > 0.3 })
        let generation = harness.rendered.last?.generation
        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 1.5), mode: .exact))
        #expect(await harness.waitForRestart(after: generation))
        let seekGeneration = try #require(harness.rendered.last?.generation)
        #expect(harness.rendered.first { $0.generation == seekGeneration }?.pts == MediaTime(seconds: 1.5))
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(harness.events.last == .endFile(.endOfFile))
        #expect(harness.rendered.last?.pts == MediaTime(value: 61, timescale: 30))
        await harness.session.shutdown()
    }

    @Test func playsFMP4Segments() async throws {
        let server = try serving()
        defer { server.stop() }
        let harness = try await load(server, "fmp4.m3u8")
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(harness.events.last == .endFile(.endOfFile))
        #expect(Set(harness.rendered.map(\.pts)).count + harness.skipped >= 58)
        await harness.session.shutdown()
    }

    /// A live stream: no duration, no seeking, and it plays the segments the playlist adds until it ends.
    @Test func playsALiveStreamUntilItEnds() async throws {
        let server = try serving()
        defer { server.stop() }
        server.setFile("/hls/live.m3u8", to: Self.livePlaylist(0..<3))
        let harness = try await load(server, "live.m3u8")
        #expect(harness.player.value(of: .playbackDuration) == nil)
        #expect(!harness.player.value(of: .playbackSeekable))
        #expect(await harness.wait { harness.session.state == .playing && harness.position > 0.2 })
        await #expect(throws: PlayerError(.notSeekable)) {
            try await harness.player.execute(.seek, SeekRequest(by: MediaTime(seconds: 1)))
        }
        #expect(harness.session.state == .playing)

        server.setFile("/hls/live.m3u8", to: Self.livePlaylist(0..<4, ended: true))
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(harness.events.last == .endFile(.endOfFile))
        #expect(harness.position > 1.9, "Played the segment added later: \(harness.position)")
        await harness.session.shutdown()
    }

    /// docs/architecture/engine.md#interruption: a stop interrupts a segment or playlist request whose server never answers.
    @Test func stopCancelsAStalledRequest() async throws {
        let server = try serving()
        defer { server.stop() }
        server.setFile("/hls/live.m3u8", to: Self.livePlaylist(0..<3))
        let harness = try await load(server, "live.m3u8")
        #expect(await harness.wait { harness.session.state == .playing })
        var behavior = LoopbackHTTPServer.Behavior()
        behavior.stallsBeforeResponse = true
        server.update(behavior)
        let requested = server.requests.count
        try #require(await harness.wait { server.requests.count > requested })

        let stopped = ContinuousClock.now
        try await harness.player.execute(.stop)
        #expect(ContinuousClock.now - stopped < .seconds(2))
        #expect(harness.session.state == .idle)
        await harness.session.shutdown()
    }

    /// docs/architecture/engine.md#interruption: a stop cancels a load whose demuxer waits for a variant playlist (a connect in
    /// the opener) or reads a segment (a source the opener returned) while it is made.
    @Test(arguments: [false, true])
    func stopCancelsALoadStalledInTheDemuxer(readingSegment: Bool) async throws {
        let server = try serving()
        defer { server.stop() }
        var behavior = LoopbackHTTPServer.Behavior()
        if readingSegment {
            // Past the playlists, inside the first segments, which the demuxer probes while opening.
            behavior.pausesAt = 4096
        } else {
            behavior.stalledPaths = ["/hls/high.m3u8"]
        }
        server.update(behavior)
        let harness = Harness(modules: [ModuleEntry(NetworkModule.self)])
        try await harness.session.attach(PresentationSurface(NSObject()))
        let url = server.url("hls/multivariant.m3u8")
        let load = Task { try await harness.player.execute(.load, LoadRequest(url)) }
        let stalledPath = readingSegment ? "/hls/ts0.ts" : "/hls/high.m3u8"
        try #require(await harness.wait { server.requests.contains { $0.path == stalledPath } })
        try await Task.sleep(for: .milliseconds(100))

        let stopped = ContinuousClock.now
        try await harness.player.execute(.stop)
        await #expect(throws: CancellationError.self) { try await load.value }
        #expect(ContinuousClock.now - stopped < .seconds(2))
        #expect(harness.session.state == .idle)
        await harness.session.shutdown()
    }

    /// docs/architecture/player-api.md#errors: a playlist whose only segment the server refuses fails with the server's
    /// answer.
    @Test func missingSegmentFailsWithTheServersAnswer() async throws {
        let server = try serving()
        defer { server.stop() }
        server.setFile("/hls/broken.m3u8", to: Data("#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:0.5,\nmissing.ts\n#EXT-X-ENDLIST\n".utf8))
        let harness = Harness(modules: [ModuleEntry(NetworkModule.self)])
        try await harness.session.attach(PresentationSurface(NSObject()))
        let error = await #expect(throws: PlayerError.self) {
            try await harness.player.execute(.load, LoadRequest(server.url("hls/broken.m3u8")))
        }
        #expect(error?.failureReason?.contains("404") == true, "\(String(describing: error))")
        await harness.session.shutdown()
    }
}
