@testable import FlowUI
import FlowController
import FlowMedia
import FlowPlayerAPI
import Foundation
import Observation
import Synchronization
import Testing

private final class Flag: Sendable {
    private let storage = Mutex(false)
    func set() { storage.withLock { $0 = true } }
    var isSet: Bool { storage.withLock { $0 } }
}

@MainActor
struct ModelTests {
    @Test func openLoadsAndPlays() async throws {
        let engine = StubEngine()
        try engine.player.set(.playbackPaused, to: true)
        let model = await engine.loadedModel()
        #expect(model.hasMedia)
        #expect(model.title == "clip.mp4")
        #expect(engine.commands == ["load"])
        #expect(!model.isPaused, "A newly opened file plays")
    }

    /// Built at the first restart, not at launch, so it never delays the first frame (PERF-02); then kept.
    @Test func controlBarWaitsForTheFirstRestart() async {
        let engine = StubEngine()
        let model = await engine.loadedModel()
        #expect(!model.controlBarReady)
        engine.player.emit(.playbackRestart)
        #expect(model.controlBarReady)
        #expect(!model.controlBarPending, "The restart ends the fallback")
        engine.stop()
        #expect(model.controlBarReady)
    }

    /// A start that never restarts (stalled decoder or audio device) still gets its controls.
    @Test func controlBarFallsBackWithoutRestart() async {
        let engine = StubEngine()
        let model = await engine.loadedModel()
        #expect(model.controlBarPending)
        await model.runControlBarFallback {}
        #expect(model.controlBarReady)
    }

    @Test func controlBarFallbackSkipsMediaClosedWhileWaiting() async {
        let engine = StubEngine()
        let model = await engine.loadedModel()
        // Closed inside the wait, not after a real delay: under parallel main-actor tests a timer may fire first.
        await model.runControlBarFallback { engine.stop() }
        #expect(!model.controlBarReady)
    }

    @Test func failedOpenShowsError() async {
        let engine = StubEngine()
        engine.loadError = PlayerError(.unsupportedFormat, detail: "demuxer: ffmpeg: invalid data")
        let model = PlayerModel(player: engine.player)
        await model.open(URL(filePath: "/tmp/broken.mp4"))
        #expect(!model.hasMedia)
        #expect(model.errorMessage == "The file format isn’t supported.")
    }

    @Test func endFileErrorClearsMedia() async {
        let engine = StubEngine()
        let model = await engine.loadedModel()
        engine.fail(PlayerError(.decodeFailed, detail: "vt: corrupt"))
        #expect(!model.hasMedia)
        #expect(model.errorMessage == "Decoding the file failed.", "The user sees the code's message, not the detail")
    }

    @Test(arguments: [
        ("/Movies/clip.mp4", "clip.mp4"),
        ("https://example.com/videos/My%20Movie.mp4?token=1", "My Movie.mp4"),
        ("https://example.com/", "example.com"),
    ])
    func titleIsTheLastPathComponent(path: String, title: String) {
        #expect(PlayerModel.title(of: path) == title)
    }

    /// docs/architecture/player-api.md#errors: a reason in the system's words follows the code's sentence.
    @Test func errorShowsTheSystemReason() async throws {
        let engine = StubEngine()
        engine.loadError = PlayerError(.cannotOpen, detail: "https://example.com/a.mp4; http: HTTP 404", failureReason: "Not found")
        let model = PlayerModel(player: engine.player)
        try await model.open(#require(URL(string: "https://example.com/a.mp4")))
        #expect(model.errorMessage == "The file can’t be opened.\nNot found")

        let playing = await engine.loadedModel()
        engine.fail(PlayerError(.readFailed, detail: "media source: lost", failureReason: "The network connection was lost."))
        #expect(playing.errorMessage == "Reading the file failed.\nThe network connection was lost.")
    }

    @Test func controlsAutoHideOnlyWhilePlayingUntouched() async throws {
        let engine = StubEngine()
        let idle = PlayerModel(player: engine.player)
        #expect(!idle.autoHides, "Nothing loaded")

        let model = await engine.loadedModel()
        #expect(model.autoHides)
        model.isHoveringControls = true
        #expect(!model.autoHides)
        model.isHoveringControls = false
        model.isMovingControlBar = true
        #expect(!model.autoHides, "Dragging the control bar keeps it")
        model.isMovingControlBar = false
        model.keepsControlsVisible = true
        #expect(!model.autoHides, "VoiceOver keeps the controls")
        model.keepsControlsVisible = false
        model.isShowingAdjustments = true
        #expect(!model.autoHides, "The adjustments panel keeps the controls")
        model.isShowingAdjustments = false
        model.setScrubbing(true)
        #expect(!model.autoHides)
        model.setScrubbing(false)
        try engine.player.set(.playbackPaused, to: true)
        #expect(!model.autoHides, "Paused: no timer (PERF-04)")
    }

    @Test func hideTimerHidesAndActivityShows() async {
        let engine = StubEngine()
        let model = await engine.loadedModel(hideDelay: .milliseconds(20))
        await model.runHideTimer()
        #expect(!model.controlsVisible)
        #expect(!model.hideTimerArmed)
        model.noteActivity()
        #expect(model.controlsVisible)
    }

    @Test func headerFollowsControlsOnlyWithMedia() async {
        let engine = StubEngine()
        let idle = PlayerModel(player: engine.player)
        idle.controlsVisible = false
        #expect(idle.headerVisible, "Without media the window buttons stay")

        let model = await engine.loadedModel(hideDelay: .milliseconds(1))
        #expect(model.headerVisible)
        await model.runHideTimer()
        #expect(!model.headerVisible)
        model.noteActivity()
        #expect(model.headerVisible)
    }

    @Test func hideTimerDoesNothingWhilePaused() async throws {
        let engine = StubEngine()
        let model = await engine.loadedModel(hideDelay: .milliseconds(1))
        try engine.player.set(.playbackPaused, to: true)
        await model.runHideTimer()
        #expect(model.controlsVisible)
    }

    @Test func hiddenControlsIgnorePositionUpdates() async {
        let engine = StubEngine()
        let model = await engine.loadedModel()
        model.controlsVisible = false
        let hidden = tracksPosition(model, engine)
        #expect(!hidden, "No SwiftUI work during playback while the controls are hidden")

        model.controlsVisible = true
        #expect(tracksPosition(model, engine))
        #expect(model.shownPosition == engine.player.value(of: .playbackPosition))
    }

    /// Whether reading `shownPosition` invalidates on a `playback.position` change.
    private func tracksPosition(_ model: PlayerModel, _ engine: StubEngine) -> Bool {
        let fired = Flag()
        withObservationTracking {
            _ = model.shownPosition
        } onChange: {
            fired.set()
        }
        let next = MediaTime(seconds: engine.player.value(of: .playbackPosition).seconds + 1)
        engine.player.publish(.playbackPosition, next)
        return fired.isSet
    }

    @Test(arguments: [
        (PixelSize(width: 1280, height: 720), CGSize(width: 1280, height: 720)),
        (PixelSize(width: 3840, height: 2160), CGSize(width: 1600, height: 900)),
        (PixelSize(width: 320, height: 180), CGSize(width: 400, height: 225)),
        (PixelSize(width: 180, height: 320), CGSize(width: 400, height: 711)),
        (PixelSize(width: 427, height: 180), CGSize(width: 534, height: 225)),
    ])
    func windowFitsVideo(video: PixelSize, expected: CGSize) {
        let size = VideoWindowSizing.contentSize(for: video, maximum: CGSize(width: 1600, height: 900))
        #expect(size == expected)
    }

    /// `window.keep-aspect` turned on: the window shrinks to the letterboxed picture.
    @Test(arguments: [
        (PixelSize(width: 1280, height: 720), CGSize(width: 1600, height: 900)),
        (PixelSize(width: 1080, height: 1920), CGSize(width: 506, height: 900)),
        (PixelSize(width: 3840, height: 1600), CGSize(width: 1600, height: 667)),
    ])
    func windowUpscalesToFill(video: PixelSize, expected: CGSize) {
        let size = VideoWindowSizing.contentSize(for: video, maximum: CGSize(width: 1600, height: 900), upscales: true)
        #expect(size == expected)
    }
}
