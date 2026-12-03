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

/// docs/architecture/player-api.md#平台整合: Now Playing follows the properties, remote commands become Commands.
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
}
