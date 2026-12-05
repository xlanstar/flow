@testable import FlowUI
import FlowController
import FlowMedia
import FlowPlayerAPI
import Foundation
import Testing

@MainActor
struct SeekingTests {
    @Test func dragPreviewsWithKeyframeAndReleaseSeeksExactly() async {
        let engine = StubEngine()
        let model = await engine.loadedModel()

        model.setScrubbing(true)
        model.seekBarValue = 10
        await settle()
        #expect(engine.seeks == [SeekRequest(to: MediaTime(seconds: 10), mode: .keyframe)])

        // While a preview is in flight, newer targets replace each other instead of piling up.
        model.seekBarValue = 20
        model.seekBarValue = 30
        await settle()
        #expect(engine.seeks.count == 1)
        #expect(model.shownPosition == MediaTime(seconds: 30), "The bar follows the pointer, not the engine")

        engine.player.emit(.playbackRestart)
        await settle()
        #expect(engine.seeks.last == SeekRequest(to: MediaTime(seconds: 30), mode: .keyframe))
        #expect(engine.seeks.count == 2)

        model.setScrubbing(false)
        await settle()
        #expect(engine.seeks.last == SeekRequest(to: MediaTime(seconds: 30), mode: .exact))
        #expect(model.scrubPosition == nil)
        #expect(model.shownPosition == MediaTime(seconds: 30))
    }

    @Test func adjustingWithoutDragSeeksExactly() async {
        let engine = StubEngine()
        let model = await engine.loadedModel()
        model.seekBarValue = 42
        await settle()
        #expect(engine.seeks == [SeekRequest(to: MediaTime(seconds: 42), mode: .exact)])
        #expect(model.scrubPosition == nil)
    }

    @Test func targetsClampToTheMedia() async {
        let engine = StubEngine(duration: MediaTime(seconds: 100))
        let model = await engine.loadedModel()
        model.seekBarValue = 500
        model.seekBarValue = -5
        await settle()
        #expect(engine.seeks.map(\.target) == [.absolute(MediaTime(seconds: 100)), .absolute(.zero)])
        #expect(model.seekBarRange == 0...100)
    }

    @Test func clickWithoutMoveDoesNotSeek() async {
        let engine = StubEngine()
        let model = await engine.loadedModel()
        model.setScrubbing(true)
        model.setScrubbing(false)
        await settle()
        #expect(engine.seeks.isEmpty)
        #expect(!model.isScrubbing)
    }

    @Test func noMediaNoSeek() async {
        let engine = StubEngine()
        let model = PlayerModel(player: engine.player)
        model.seekBarValue = 10
        model.perform(InputCommand("seek", ["5"]))
        await settle()
        #expect(engine.seeks.isEmpty)
        #expect(model.seekBarRange.upperBound > 0, "Valid slider range without media")
    }

    @Test func hoverTimeFollowsTheTrack() async {
        let engine = StubEngine(duration: MediaTime(seconds: 100))
        let model = await engine.loadedModel()
        let inset = PlayerDesign.seekBarTrackInset
        // A 220-point bar has a 200-point track.
        #expect(model.seekTime(at: inset, width: 220) == .zero)
        #expect(model.seekTime(at: inset + 50, width: 220) == MediaTime(seconds: 25))
        #expect(model.seekTime(at: inset + 49.8, width: 220) == MediaTime(seconds: 25), "Whole points")
        #expect(model.seekTime(at: 0, width: 220) == .zero)
        #expect(model.seekTime(at: 300, width: 220) == MediaTime(seconds: 100))
        #expect(model.seekTime(at: 10, width: 2 * inset) == nil, "No track")
        #expect(PlayerModel(player: StubEngine(duration: nil).player).seekTime(at: 50, width: 220) == nil)
    }

    /// `playback.seekable` false (a live stream): no seek bar time, and seek bindings are off; forward frame steps stay.
    @Test func unseekableMediaOffersNoSeeking() async {
        let engine = StubEngine(isSeekable: false)
        let model = await engine.loadedModel()
        #expect(!model.isSeekable)
        #expect(model.seekTime(at: 50, width: 220) == nil)
        #expect(!model.canPerform(InputCommand("seek", ["5"])))
        #expect(!model.canPerform(InputCommand("frame-step", ["-1"])))
        #expect(model.canPerform(InputCommand("frame-step")))
        #expect(model.canPerform(InputCommand("cycle", ["playback.paused"])))
        model.perform(InputCommand("seek", ["5"]))
        await settle()
        #expect(engine.seeks.isEmpty)
    }

    @Test func thumbnailsAskTheEngineAtTheDisplayScale() async throws {
        let engine = StubEngine()
        let model = await engine.loadedModel()
        var requests: [PixelSize] = []
        engine.player.provideThumbnails { time, maxSize in
            requests.append(maxSize)
            return VideoThumbnail(time: time, size: PixelSize(width: 320, height: 180), contents: NSObject())
        }
        #expect(await model.thumbnail(at: MediaTime(seconds: 3), scale: 2)?.time == MediaTime(seconds: 3))
        #expect(requests == [PixelSize(width: 320, height: 320)])

        try engine.player.set(.windowThumbnails, to: false)
        #expect(await model.thumbnail(at: MediaTime(seconds: 3), scale: 2) == nil)
        #expect(requests.count == 1, "Off asks nothing")
    }
}
