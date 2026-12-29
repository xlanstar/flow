@_spi(Benchmark) @testable import FlowEngine
import CoreVideo
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import FlowTestSupport
import Synchronization
import Testing

/// `RenderLoop` on a virtual host clock: the stall fallback's deadlines and catch-up follow the injected clock.
/// The timer is added to the test thread's run loop, which never runs, so only the deadlines are exercised.
struct RenderLoopTests {
    let host = ManualHostClock()
    let shared = PlaybackAtomics(statistics: PlaybackStatistics())
    let queue = FrameQueue(capacity: 64)
    let pipeline = CountingPipeline()
    let sync: SyncController
    let loop: RenderLoop
    let buffer: CVPixelBuffer

    init() throws {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        self.buffer = try #require(buffer)
        shared.setTracks(video: true, audio: false)
        let clock = PlaybackClock(hostClock: host, anchor: ClockAnchor(hostTime: host.now(), media: 0, rate: 1))
        sync = SyncController(clock: clock, shared: shared)
        loop = RenderLoop(
            sync: sync,
            shared: shared,
            queue: queue,
            presenter: StubPresenter(),
            latency: PresentationLatencyEstimator(),
            frameRate: 30
        )
        loop.setPipeline(pipeline)
        push(0...29)
        shared.playing.store(true, ordering: .relaxed)
    }

    func push(_ indices: ClosedRange<Int64>, generation: UInt32 = 1) {
        for index in indices {
            _ = queue.push(VideoFrame(
                pixelBuffer: buffer, pts: MediaTime(value: index, timescale: 30), duration: MediaTime(value: 1, timescale: 30),
                color: .bt709, geometry: .identity, generation: generation
            ))
        }
    }

    func vsync(headroom: Double = 1) {
        let now = host.now()
        loop.vsync(VSyncTiming(targetTime: now, presentationTime: now, interval: 16_666_667, headroom: headroom))
    }

    @Test("A plan that follows the headroom is drawn again when it changes; others are not")
    func headroomChangesRedrawOnlyPlansThatFollowIt() {
        defer { loop.detach() }
        shared.playing.store(false, ordering: .relaxed)
        loop.activate()
        vsync(headroom: 2)
        #expect(pipeline.renders.load(ordering: .relaxed) == 1)
        vsync(headroom: 4)
        #expect(pipeline.renders.load(ordering: .relaxed) == 1, "The compositor follows the headroom itself")

        loop.setPipeline(pipeline, followsHeadroom: true)
        vsync(headroom: 4)
        #expect(pipeline.renders.load(ordering: .relaxed) == 2, "A new pipeline draws")
        vsync(headroom: 4)
        #expect(pipeline.renders.load(ordering: .relaxed) == 2)
        vsync(headroom: 3)
        #expect(pipeline.renders.load(ordering: .relaxed) == 3)
    }

    @Test("A deferred render is drawn again at the next vsync, even while paused")
    func deferredRenderDrawsAgain() {
        defer { loop.detach() }
        shared.playing.store(false, ordering: .relaxed)
        pipeline.deferrals.store(1, ordering: .relaxed)
        loop.activate()
        vsync()
        #expect(pipeline.renders.load(ordering: .relaxed) == 1)
        // A local: `#expect` cannot take the noncopyable flag.
        var displayed = shared.displayed.isSet(for: shared.currentGeneration)
        #expect(!displayed, "Nothing reached a drawable")
        #expect(shared.statistics.snapshot().framesRendered == 0)
        vsync()
        #expect(pipeline.renders.load(ordering: .relaxed) == 2)
        displayed = shared.displayed.isSet(for: shared.currentGeneration)
        #expect(displayed)
        #expect(shared.statistics.snapshot().framesRendered == 1)
        vsync()
        #expect(pipeline.renders.load(ordering: .relaxed) == 2, "Drawn: the picture stays")
        #expect(shared.statistics.snapshot().framesDropped == 0)
    }

    @Test func aRejectedRenderIsNotCountedRendered() {
        defer { loop.detach() }
        pipeline.rejects.store(true, ordering: .relaxed)
        loop.activate()
        vsync()
        #expect(pipeline.renders.load(ordering: .relaxed) == 1)
        #expect(shared.statistics.snapshot().framesRendered == 0)
    }

    @Test func aVSyncThatReplacesADeferredFrameCountsItDropped() {
        defer { loop.detach() }
        pipeline.deferrals.store(1, ordering: .relaxed)
        loop.activate()
        vsync()
        #expect(pipeline.renders.load(ordering: .relaxed) == 1)

        // Frame 1 (33 ms) is due at 50 ms; frame 0 never reached a drawable.
        host.advance(milliseconds: 50)
        vsync()
        #expect(pipeline.lastPTS.load(ordering: .relaxed) == MediaTime(value: 1, timescale: 30).nanoseconds)
        let stats = shared.statistics.snapshot()
        #expect(stats.framesRendered == 1 && stats.framesDropped == 1)
    }

    @Test func aVSyncThatSkipsDueFramesCountsThemDropped() {
        defer { loop.detach() }
        loop.activate()
        vsync()

        // Frames 0...6 are due at 200 ms; 1...5 were never chosen.
        host.advance(milliseconds: 200)
        vsync()
        #expect(pipeline.lastPTS.load(ordering: .relaxed) == MediaTime(value: 6, timescale: 30).nanoseconds)
        let stats = shared.statistics.snapshot()
        #expect(stats.framesDropped == 5 && stats.framesHidden == 0)
    }

    /// Counted by what chose it: a frame chosen at a vsync, whose render was deferred, is dropped.
    @Test func aCatchUpThatReplacesADeferredFrameCountsItDropped() {
        defer { loop.detach() }
        pipeline.deferrals.store(1, ordering: .relaxed)
        loop.activate()
        vsync()

        // Frame 1 (33 ms) is due at 50 ms; frame 0 never reached a drawable.
        host.advance(milliseconds: 50)
        loop.catchUp()
        let stats = shared.statistics.snapshot()
        #expect(stats.framesDropped == 1 && stats.framesHidden == 0)
    }

    @Test func aDeferredRedrawOfADrawnFrameDoesNotCountItDropped() {
        defer { loop.detach() }
        loop.activate()
        vsync()
        pipeline.deferrals.store(1, ordering: .relaxed)
        loop.setPipeline(pipeline)
        vsync()
        #expect(pipeline.renders.load(ordering: .relaxed) == 2)

        host.advance(milliseconds: 50)
        vsync()
        #expect(pipeline.lastPTS.load(ordering: .relaxed) == MediaTime(value: 1, timescale: 30).nanoseconds)
        let stats = shared.statistics.snapshot()
        #expect(stats.framesRendered == 2 && stats.framesDropped == 0)
    }

    @Test func vsyncPushesTheFallbackOutOnTheHostClock() {
        defer { loop.detach() }
        loop.activate()
        let stall = loop.stallInterval
        #expect(stall == 83_333_333)
        let armed = host.now().advanced(by: stall)
        #expect(loop.fallbackDeadline == armed)

        // More than half the stall interval left: the timer stays.
        host.advance(nanoseconds: stall / 4)
        vsync()
        #expect(loop.fallbackDeadline == armed)

        host.advance(nanoseconds: stall / 2)
        vsync()
        #expect(loop.fallbackDeadline == host.now().advanced(by: stall))

        loop.detach()
        #expect(loop.fallbackDeadline == nil)
    }

    /// docs/architecture/rendering.md#frame-graph: a Frame Graph's output frame rate may change during playback.
    @Test func aNewFrameRateSetsTheStallIntervalAndTheLag() {
        defer { loop.detach() }
        loop.activate()
        #expect(loop.stallInterval == 83_333_333)
        host.advance(milliseconds: 10)
        loop.setFrameRate(60)
        #expect(loop.stallInterval == 41_666_666)
        #expect(loop.fallbackDeadline == host.now().advanced(by: 41_666_666), "Armed again from now")

        loop.setFrameRate(nil)
        #expect(loop.stallInterval == 83_333_333, "30 fps when unknown")
        loop.setFrameRate(60)
        // The last frame (pts 29/30 s) is due 1/60 s, not 1/30 s, before the next one is late.
        vsync()
        host.advance(milliseconds: 1500)
        vsync()
        #expect(queue.isEmpty)
        let expected: Int64 = 1_510_000_000 - 966_666_666 - 16_666_666
        #expect(abs(shared.videoLag(in: 1) - expected) < 1_000_000)

        // Paused with the frame chosen: catch-up disarms the fallback.
        shared.playing.store(false, ordering: .relaxed)
        loop.catchUp()
        #expect(loop.fallbackDeadline == nil)
        loop.setFrameRate(24)
        #expect(loop.fallbackDeadline == nil, "A disarmed fallback stays disarmed")
    }

    @Test func catchUpConsumesFramesDueOnTheHostClock() {
        defer { loop.detach() }
        loop.activate()
        vsync()
        #expect(pipeline.renders.load(ordering: .relaxed) == 1)

        // Vsync stalls for 200 ms of host time: frames 0...6 are due; 1...5 were never drawn.
        host.advance(milliseconds: 200)
        loop.catchUp()
        #expect(queue.peek()?.pts == MediaTime(value: 7, timescale: 30))
        let stats = shared.statistics.snapshot()
        #expect(stats.framesHidden == 5 && stats.framesDropped == 0, "Nothing visible was dropped")
        #expect(loop.fallbackDeadline == host.now().advanced(by: loop.stallInterval))
        #expect(pipeline.renders.load(ordering: .relaxed) == 1, "Catch-up does not draw")

        // The next vsync draws the frame catch-up chose.
        vsync()
        #expect(pipeline.renders.load(ordering: .relaxed) == 2)
        #expect(pipeline.lastPTS.load(ordering: .relaxed) == MediaTime(value: 6, timescale: 30).nanoseconds)
    }

    @Test func aVSyncThatReplacesTheCatchUpFrameCountsItHidden() {
        defer { loop.detach() }
        loop.activate()
        vsync()
        host.advance(milliseconds: 200)
        loop.catchUp()
        #expect(shared.statistics.snapshot().framesHidden == 5)

        // Frame 7 (233 ms) is due at 250 ms; frame 6, which catch-up chose, was never drawn.
        host.advance(milliseconds: 50)
        vsync()
        #expect(pipeline.renders.load(ordering: .relaxed) == 2)
        #expect(pipeline.lastPTS.load(ordering: .relaxed) == MediaTime(value: 7, timescale: 30).nanoseconds)
        let stats = shared.statistics.snapshot()
        #expect(stats.framesHidden == 6 && stats.framesDropped == 0)
    }

    /// A seek discards the frame catch-up chose, uncounted like the other frames it discards (`FrameQueue.dropStale`).
    @Test(arguments: [false, true])
    func aSeekDoesNotCountTheCatchUpFrameHidden(nextIsCatchUp: Bool) {
        defer { loop.detach() }
        loop.activate()
        vsync()
        host.advance(milliseconds: 200)
        loop.catchUp()
        #expect(shared.statistics.snapshot().framesHidden == 5)

        _ = shared.beginGeneration(seekingTo: MediaTime(value: 20, timescale: 30).nanoseconds, landing: .exact)
        sync.hold(at: MediaTime(value: 20, timescale: 30).nanoseconds)
        push(20...21, generation: 2)
        if nextIsCatchUp { loop.catchUp() } else { vsync() }
        #expect(shared.shownFrame.pts(in: 2) == MediaTime(value: 20, timescale: 30).nanoseconds)
        let stats = shared.statistics.snapshot()
        #expect(stats.framesHidden == 5 && stats.framesDropped == 0)
    }

    /// docs/architecture/engine.md#frame-stepping: the frame chosen, with its generation, for a frame step to start from.
    @Test func vsyncAndCatchUpPublishTheFrameChosen() {
        defer { loop.detach() }
        #expect(shared.shownFrame.load().generation == 0, "Nothing chosen yet")
        loop.activate()
        vsync()
        #expect(shared.shownFrame.pts(in: 1) == 0)
        host.advance(milliseconds: 100)
        vsync()
        #expect(shared.shownFrame.pts(in: 1) == MediaTime(value: 3, timescale: 30).nanoseconds)

        // Chosen without drawing while vsync stalls.
        host.advance(milliseconds: 100)
        loop.catchUp()
        #expect(pipeline.lastPTS.load(ordering: .relaxed) == MediaTime(value: 3, timescale: 30).nanoseconds)
        #expect(shared.shownFrame.pts(in: 1) == MediaTime(value: 6, timescale: 30).nanoseconds)
        #expect(shared.shownFrame.pts(in: 2) == nil, "Only for its generation")
    }

    @Test func vsyncStartsTheHostClockOnceVideoIsReady() {
        defer { loop.detach() }
        sync.hold(at: 0)
        vsync()
        #expect(!sync.clock.anchor().isRunning, "No frame queued through the writer yet")
        shared.videoReady.set(1)
        vsync()
        #expect(sync.clock.anchor() == ClockAnchor(hostTime: host.now(), media: 0, rate: 1))
    }

    @Test func publishesHowLateTheNextFrameIs() {
        defer { loop.detach() }
        vsync()
        #expect(shared.videoLag(in: 1) == 0, "Frames are queued")
        // Every frame is due; the last (pts 29/30 s) has been shown 500 ms past its duration.
        host.advance(milliseconds: 1500)
        vsync()
        #expect(queue.isEmpty)
        #expect(abs(shared.videoLag(in: 1) - 500_000_000) < 1_000_000)
        #expect(shared.videoLag(in: 2) == 0, "Only for the generation it was measured in")
    }

    @Test func pausedCatchUpDisarmsOnceTheFrameIsChosen() {
        defer { loop.detach() }
        shared.playing.store(false, ordering: .relaxed)
        loop.activate()
        loop.catchUp()
        #expect(loop.fallbackDeadline == nil, "Nothing left to consume while paused (PERF-04)")
    }
}

/// docs/architecture/engine.md#frame-stepping: forward steps on the Render thread, paused on a virtual host clock. The loop starts
/// with frames 0...2 queued and frame 0 on screen.
struct RenderLoopStepTests {
    let host = ManualHostClock()
    let shared = PlaybackAtomics(statistics: PlaybackStatistics())
    let queue = FrameQueue(capacity: 64)
    let pipeline = CountingPipeline()
    let presenter = SwitchPresenter()
    let sync: SyncController
    let loop: RenderLoop
    let buffer: CVPixelBuffer

    init() throws {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        self.buffer = try #require(buffer)
        shared.setTracks(video: true, audio: false)
        sync = SyncController(clock: PlaybackClock(hostClock: host), shared: shared)
        sync.hold(at: 0)
        loop = RenderLoop(
            sync: sync, shared: shared, queue: queue, presenter: presenter, latency: PresentationLatencyEstimator(), frameRate: 30
        )
        loop.setPipeline(pipeline)
        push(0...2)
        loop.activate()
        vsync()
    }

    func push(_ indices: ClosedRange<Int64>, generation: UInt32 = 1) {
        for index in indices {
            _ = queue.push(VideoFrame(
                pixelBuffer: buffer, pts: MediaTime(value: index, timescale: 30), duration: MediaTime(value: 1, timescale: 30),
                color: .bt709, geometry: .identity, generation: generation
            ))
        }
    }

    func vsync() {
        let now = host.now()
        loop.vsync(VSyncTiming(targetTime: now, presentationTime: now, interval: 16_666_667))
    }

    func time(_ index: Int64) -> Int64 { MediaTime(value: index, timescale: 30).nanoseconds }

    /// Requests a step as the control plane does, which also starts vsync.
    func requestStep(in generation: Generation = 1) {
        shared.frameSteps.request(in: generation)
        loop.activate()
    }

    var drawn: Int64 { pipeline.lastPTS.load(ordering: .relaxed) }

    @Test func aStepShowsTheNextFrameAndHoldsTheClockThere() {
        defer { loop.detach() }
        #expect(drawn == time(0))
        #expect(!presenter.isActive, "Paused with the frame on screen")
        requestStep()
        #expect(presenter.isActive)
        host.advance(milliseconds: 500)
        vsync()
        #expect(drawn == time(1))
        #expect(sync.clock.anchor().media == time(1))
        #expect(!sync.clock.anchor().isRunning)
        #expect(shared.resumePoint.pts(in: 1) == time(1))
        #expect(shared.startTime(of: 1) == time(1))
        #expect(shared.shownFrame.pts(in: 1) == time(1))
        #expect(shared.frameSteps.done(in: 1) == 1)
        #expect(!presenter.isActive, "Done: vsync stops (PERF-04)")
        let stats = shared.statistics.snapshot()
        #expect(stats.framesRendered == 2 && stats.framesDropped == 0)

        loop.activate()
        vsync()
        #expect(drawn == time(1), "The next vsync keeps it")
        #expect(pipeline.renders.load(ordering: .relaxed) == 2)
    }

    @Test func aStepWaitsForTheDecoderWithVSyncOn() {
        defer { loop.detach() }
        requestStep()
        requestStep()
        vsync()
        vsync()
        #expect(drawn == time(2))
        requestStep()
        vsync()
        #expect(queue.isEmpty)
        #expect(drawn == time(2))
        #expect(presenter.isActive, "Waits for the decoder's next frame")
        #expect(shared.frameSteps.pending(in: 1) == 1)
        push(3...3)
        vsync()
        #expect(drawn == time(3))
        #expect(shared.frameSteps.done(in: 1) == 3)
        #expect(!presenter.isActive)
    }

    @Test func aStepAtTheEndCompletesOnTheLastFrame() {
        defer { loop.detach() }
        requestStep()
        vsync()
        requestStep()
        vsync()
        #expect(drawn == time(2))
        shared.videoEnded.set(1)
        requestStep()
        vsync()
        #expect(drawn == time(2))
        #expect(sync.clock.anchor().media == time(2))
        #expect(shared.frameSteps.pending(in: 1) == 0)
        #expect(!presenter.isActive)
    }

    @Test func aSeekCancelsTheSteps() {
        defer { loop.detach() }
        requestStep()
        _ = shared.beginGeneration(seekingTo: time(5), landing: .exact)
        sync.hold(at: time(5))
        vsync()
        #expect(drawn == time(0))
        #expect(sync.clock.anchor().media == time(5))
        #expect(shared.resumePoint.load().generation == 0)
        push(5...6, generation: 2)
        vsync()
        #expect(drawn == time(5), "The seek's frame, not a step")
        #expect(shared.frameSteps.done(in: 2) == 0)
        #expect(!presenter.isActive)
    }

    @Test func catchUpTakesStepsWithoutDrawing() {
        defer { loop.detach() }
        requestStep()
        requestStep()
        loop.catchUp()
        #expect(sync.clock.anchor().media == time(1))
        #expect(shared.shownFrame.pts(in: 1) == time(1))
        #expect(loop.fallbackDeadline != nil, "A step waits")
        loop.catchUp()
        #expect(sync.clock.anchor().media == time(2))
        #expect(loop.fallbackDeadline == nil, "Done")
        #expect(drawn == time(0), "Catch-up does not draw")
        let stats = shared.statistics.snapshot()
        #expect(stats.framesHidden == 1 && stats.framesDropped == 0, "Frame 1 was chosen and never drawn")
        vsync()
        #expect(drawn == time(2))
    }

    @Test func aVSyncStepThatReplacesTheCatchUpStepCountsItHidden() {
        defer { loop.detach() }
        requestStep()
        requestStep()
        loop.catchUp()
        #expect(drawn == time(0))
        vsync()
        #expect(drawn == time(2))
        let stats = shared.statistics.snapshot()
        #expect(stats.framesHidden == 1 && stats.framesDropped == 0, "Frame 1 was chosen and never drawn")
    }

    @Test func playingVSyncIgnoresSteps() {
        defer { loop.detach() }
        shared.playing.store(true, ordering: .releasing)
        sync.clock.set(ClockAnchor(hostTime: host.now(), media: 0, rate: 1))
        requestStep()
        vsync()
        #expect(drawn == time(0))
        #expect(shared.frameSteps.done(in: 1) == 0)
        #expect(shared.resumePoint.load().generation == 0)
    }

    /// A frame step must not stop vsync until it is taken, but must not keep it running while playing either.
    @Test func aStepThatLostToAPlayLeavesNothingPending() {
        defer { loop.detach() }
        requestStep()
        // The control plane plays (host driver: the clock starts at once) and cancels the step.
        shared.frameSteps.cancel(in: 1)
        shared.videoReady.set(1)
        sync.play()
        vsync()
        #expect(drawn == time(0))
        #expect(shared.frameSteps.done(in: 1) == 0)
        sync.pause()
        vsync()
        #expect(!presenter.isActive)
    }
}

final class SwitchPresenter: Presenter, @unchecked Sendable {
    let target = DisplayTarget(size: PixelSize(width: 640, height: 360), refreshRateRange: 60...60)
    private(set) var isActive = false
    func startVSync() { isActive = true }
    func stopVSync() { isActive = false }
    func setFrameRateRange(_ range: FrameRateRange) {}
    func apply(_ output: DisplayPlan.Output) {}
}

final class CountingPipeline: DisplayPipeline, Sendable {
    let renders = Atomic<Int>(0)
    let lastPTS = Atomic<Int64>(-1)
    /// Renders left to defer, as with a drawable of another plan.
    let deferrals = Atomic<Int>(0)
    /// Renders are rejected, as with a pixel format the pipeline cannot draw.
    let rejects = Atomic<Bool>(false)

    func render(_ frame: VideoFrame, overlay: OverlayFrame?, for vsync: VSyncTiming) -> RenderResult {
        renders.wrappingAdd(1, ordering: .relaxed)
        lastPTS.store(frame.pts.nanoseconds, ordering: .relaxed)
        if rejects.load(ordering: .relaxed) { return .rejected }
        guard deferrals.load(ordering: .relaxed) > 0 else { return .committed }
        deferrals.wrappingSubtract(1, ordering: .relaxed)
        return .deferred
    }
}

private final class StubPresenter: Presenter {
    let target = DisplayTarget(size: PixelSize(width: 640, height: 360), refreshRateRange: 60...60)
    func startVSync() {}
    func stopVSync() {}
    func setFrameRateRange(_ range: FrameRateRange) {}
    func apply(_ output: DisplayPlan.Output) {}
}
