@testable import FlowUI
import FlowController
import FlowMedia
import FlowPlayerAPI
import Foundation
import Testing

@MainActor
final class RecordingNowPlayingCenter: NowPlayingCenter {
    var onCommand: (@MainActor (RemoteCommand) async -> Void)?
    private(set) var shown: [NowPlayingInfo?] = []
    var latest: NowPlayingInfo? { shown.last.flatMap(\.self) }

    func show(_ info: NowPlayingInfo?) {
        shown.append(info)
    }
}

/// docs/architecture/player-api.md#platform-integration: Now Playing follows the properties, remote commands become Commands.
@MainActor
struct NowPlayingTests {
    @Test func followsPlaybackWithoutPositionUpdates() async throws {
        let engine = StubEngine()
        let center = RecordingNowPlayingCenter()
        let nowPlaying = NowPlaying(player: engine.player, center: center)
        #expect(center.shown.isEmpty, "Nothing is shown before media")

        try await engine.player.execute(.load, LoadRequest(URL(filePath: "/tmp/clip.mp4")))
        engine.player.publish(.playbackState, .playing)
        let playing = try #require(center.latest)
        #expect(playing.title == "clip.mp4" && playing.duration == 100 && playing.state == .playing && playing.rate == 1)
        #expect(playing.isSeekable)

        // Playing: the system advances the elapsed time itself.
        let count = center.shown.count
        for second in 1...5 {
            engine.player.publish(.playbackPosition, MediaTime(seconds: Double(second)))
        }
        #expect(center.shown.count == count)

        engine.player.publish(.playbackState, .paused)
        let paused = try #require(center.latest)
        #expect(paused.state == .paused && paused.rate == 0 && paused.elapsed == 5)

        try await engine.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 42)))
        #expect(center.latest?.elapsed == 42)

        // Paused, a forward frame step moves the position without a seek.
        engine.player.publish(.playbackPosition, MediaTime(seconds: 42.5))
        #expect(center.latest?.elapsed == 42.5)

        try engine.player.set(.playbackRate, to: 1.5)
        engine.player.publish(.playbackState, .playing)
        #expect(center.latest?.rate == 1.5)

        engine.stop()
        #expect(center.shown.last == .some(nil))
        _ = nowPlaying
    }

    /// A seek while playing never shows paused (frames after it came late while the system reacted): one update when it
    /// lands, with the target, not the old position advanced by the rate.
    @Test func playingSeekStaysPlaying() async throws {
        let engine = StubEngine()
        let center = RecordingNowPlayingCenter()
        let nowPlaying = NowPlaying(player: engine.player, center: center)
        try await engine.player.execute(.load, LoadRequest(URL(filePath: "/tmp/clip.mp4")))
        engine.player.publish(.playbackState, .playing)
        engine.player.publish(.playbackPosition, MediaTime(seconds: 5))
        let count = center.shown.count

        seek(engine, to: 42)
        #expect(center.shown.count == count, "Nothing is published until the seek lands")
        land(engine)
        #expect(center.shown.count == count + 1)
        let landed = try #require(center.latest)
        #expect(landed.state == .playing && landed.rate == 1 && landed.elapsed == 42)

        // Pausing during a seek shows paused at once.
        seek(engine, to: 60)
        try engine.player.set(.playbackPaused, to: true)
        let paused = try #require(center.latest)
        #expect(paused.state == .paused && paused.rate == 0 && paused.elapsed == 60)
        _ = nowPlaying
    }

    @Test func pausedSeekStaysPaused() async throws {
        let engine = StubEngine()
        let center = RecordingNowPlayingCenter()
        let nowPlaying = NowPlaying(player: engine.player, center: center)
        try await engine.player.execute(.load, LoadRequest(URL(filePath: "/tmp/clip.mp4"), paused: true))
        engine.player.publish(.playbackState, .paused)
        let count = center.shown.count

        seek(engine, to: 42)
        land(engine)
        #expect(center.shown.count == count + 1)
        #expect(center.shown.dropFirst(count).allSatisfy { $0?.state == .paused && $0?.rate == 0 })
        #expect(center.latest?.elapsed == 42)
        _ = nowPlaying
    }

    /// Begins a seek like `PlayerSession`: the state, then the position, then the event.
    private func seek(_ engine: StubEngine, to seconds: Double) {
        engine.player.publish(.playbackState, .seeking)
        engine.player.publish(.playbackPosition, MediaTime(seconds: seconds))
        engine.player.emit(.seek(MediaTime(seconds: seconds)))
    }

    /// Lands a seek like `PlayerSession`: the state, the event, then the position, which has advanced since if playing.
    private func land(_ engine: StubEngine) {
        let paused = engine.player.value(of: .playbackPaused)
        let position = engine.player.value(of: .playbackPosition)
        engine.player.publish(.playbackState, paused ? .paused : .playing)
        engine.player.emit(.playbackRestart)
        if !paused { engine.player.publish(.playbackPosition, position + MediaTime(seconds: 0.1)) }
    }

    @Test(arguments: [
        (RemoteCommand.togglePlayPause, ["load", "pause"]),
        (RemoteCommand.pause, ["load", "pause"]),
        (RemoteCommand.play, ["load", "play"]),
    ])
    func playAndPause(command: RemoteCommand, expected: [String]) async throws {
        let engine = StubEngine()
        let center = RecordingNowPlayingCenter()
        let nowPlaying = NowPlaying(player: engine.player, center: center)
        try await engine.player.execute(.load, LoadRequest(URL(filePath: "/tmp/clip.mp4")))
        await center.onCommand?(command)
        #expect(engine.commands == expected)
        _ = nowPlaying
    }

    @Test func skipAndChangePosition() async throws {
        let engine = StubEngine()
        let center = RecordingNowPlayingCenter()
        let nowPlaying = NowPlaying(player: engine.player, center: center)
        try await engine.player.execute(.load, LoadRequest(URL(filePath: "/tmp/clip.mp4")))
        await center.onCommand?(.seek(30))
        await center.onCommand?(.skip(NowPlaying.skipInterval))
        await center.onCommand?(.skip(-NowPlaying.skipInterval))
        #expect(engine.seeks == [
            SeekRequest(to: MediaTime(seconds: 30)),
            SeekRequest(by: MediaTime(seconds: 10)),
            SeekRequest(by: MediaTime(seconds: -10)),
        ])
        #expect(engine.targets.map(\.seconds) == [30, 40, 30])
        _ = nowPlaying
    }

    /// A live stream: the system's skip and position commands are off.
    @Test func unseekableMediaShowsItself() async throws {
        let engine = StubEngine(duration: nil, isSeekable: false)
        let center = RecordingNowPlayingCenter()
        let nowPlaying = NowPlaying(player: engine.player, center: center)
        try await engine.player.execute(.load, LoadRequest(#require(URL(string: "https://example.com/live.m3u8"))))
        let shown = try #require(center.latest)
        #expect(!shown.isSeekable && shown.duration == nil)
        _ = nowPlaying
    }
}
