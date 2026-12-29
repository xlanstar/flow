@_spi(Testing) @testable import FlowEngine
import FlowController
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import Synchronization
import Testing

/// docs/architecture/engine.md#frame-stepping with mock modules, real threads, and real time (`MockMedia`: 30 fps, a keyframe every
/// 10 frames). Forward steps take queued frames on the Render thread; backward steps, and forward without a display, seek.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct FrameStepTests {
    /// PTS of frame `index` in nanoseconds, as the clock and the seek target carry it.
    static func frame(_ index: Int64) -> Int64 {
        MediaTime(value: index, timescale: 30).nanoseconds
    }

    /// Runs a forward `frame-step` and waits until frame `index` is on screen and the position; it neither seeks nor
    /// restarts playback, so no event.
    func stepForward(to index: Int64, _ harness: Harness) async throws {
        let events = harness.events.count
        try await harness.player.execute(.frameStep, .forward)
        #expect(harness.player.value(of: .playbackPaused))
        try #require(await harness.wait { harness.shownIndex == index && harness.positionIndex == index })
        #expect(harness.events.count == events, "No seek or playbackRestart")
    }

    /// Runs `frame-step -1` and waits until its seek restarts; each is one `seek`, from the frame on screen, and one
    /// `playbackRestart`.
    func stepBack(_ harness: Harness) async throws {
        let seeks = harness.seeks.count
        let restarts = harness.restarts
        let shown = harness.shownIndex
        try await harness.player.execute(.frameStep, .backward)
        #expect(harness.player.value(of: .playbackPaused))
        #expect(harness.seeks.count == seeks + 1)
        #expect(harness.seeks.last?.nanoseconds == Self.frame(shown), "From the frame on screen")
        try #require(await harness.wait { harness.restarts == restarts + 1 })
        #expect(await harness.wait { harness.positionIndex == harness.shownIndex })
    }

    /// From playback the first step pauses and shows the frame after the one on screen; forward steps stay in the
    /// generation, a back step seeks, and forward continues from its frame without a seek.
    @Test func framesStepForwardAndBack() async throws {
        let harness = Harness(media: MockMedia(duration: 1.5))
        let session = harness.session
        try await harness.start()
        try #require(await harness.wait { session.state == .playing && harness.renders > 2 })

        try await harness.player.execute(.frameStep, .forward)
        #expect(session.state == .paused)
        try #require(await harness.wait { harness.positionIndex == harness.shownIndex })
        let start = harness.shownIndex
        #expect(harness.seeks.isEmpty)
        #expect(harness.shownGeneration == 1, "Still the load's generation")

        try await stepForward(to: start + 1, harness)
        try await stepForward(to: start + 2, harness)
        try await stepBack(harness)
        #expect(harness.shownIndex == start + 1)
        #expect(harness.shownGeneration == 2)
        try await stepForward(to: start + 2, harness)
        #expect(harness.shownGeneration == 2, "From the back step's queue")
        #expect(session.state == .paused)
        await session.shutdown()
    }

    /// Past the frames queued when paused (the high water), each step waits for the decoder to refill the queue; every
    /// frame shows once, in order, without a decoder flush.
    @Test func forwardStepsPastTheHighWaterShowEveryFrame() async throws {
        let harness = Harness(media: MockMedia(duration: 2))
        try await harness.start(paused: true)
        try #require(await harness.wait { harness.restarts == 1 && harness.renders > 0 && harness.shownIndex == 0 })
        let flushes = harness.videoDecoders[0].counters.flushes.load(ordering: .relaxed)

        for index in Int64(1)...20 {
            try await stepForward(to: index, harness)
        }
        #expect(harness.videoDecoders[0].counters.flushes.load(ordering: .relaxed) == flushes)
        #expect(harness.seeks.isEmpty)
        #expect(harness.restarts == 1)
        #expect(harness.session.state == .ready, "Paused since the load")
        var shown: [Int64] = []
        for entry in harness.runtime.renders.snapshot where shown.last != Harness.index(entry.pts) {
            shown.append(Harness.index(entry.pts))
        }
        #expect(shown == Array(0...20))
        #expect(harness.runtime.renders.snapshot.allSatisfy { $0.generation == 1 })
        await harness.session.shutdown()
    }

    /// Playback resumes where the steps hold the clock: audio that played before the pause starts again there, so the
    /// clock never returns to the pause and video continues with the next frame.
    @Test(arguments: [false, true])
    func playAfterStepsResumesAtTheLastStep(playedBefore: Bool) async throws {
        let harness = Harness(media: MockMedia(duration: 3))
        let session = harness.session
        try await harness.start(paused: !playedBefore)
        if playedBefore {
            try #require(await harness.wait { session.state == .playing && harness.renders > 10 })
            let output = try #require(harness.outputs.last)
            try #require(await harness.wait { output.audiblePulls.load(ordering: .relaxed) > 5 })
            // Pauses, with the clock at the frame after the one on screen.
            try await harness.player.execute(.frameStep, .forward)
        }
        try #require(await harness.wait { harness.restarts == 1 && harness.positionIndex == harness.shownIndex })
        let start = harness.shownIndex
        for index in start + 1...start + 10 {
            try await stepForward(to: index, harness)
        }
        let resume = Self.frame(start + 10)
        let renders = harness.runtime.renders.snapshot.count
        let skipped = harness.player.statistics.playback.framesDropped

        try await harness.player.execute(.play)
        var positions: [Int64] = []
        let deadline = ContinuousClock.now + .milliseconds(400)
        while ContinuousClock.now < deadline {
            positions.append(session.position.nanoseconds)
            try await Task.sleep(for: .milliseconds(2))
        }
        // Audio heard at `resume` anchors the clock at its presentation time, so reading it now may be up to the output
        // latency earlier; where it paused is 10 frames earlier.
        let latency = MockAudioOutput.period + MockAudioOutput.latency
        #expect(positions.allSatisfy { $0 >= resume - latency }, "Never back to where it paused")
        #expect(try #require(positions.last) > resume + 100_000_000, "Playing")
        let after = harness.runtime.renders.snapshot.dropFirst(renders).map { Harness.index($0.pts) }
        let first = try #require(after.first)
        let late = Int64(harness.player.statistics.playback.framesDropped - skipped)
        #expect(first > start + 10 && first <= start + 12 + late, "The frame after the last step, or one dropped; \(late) late")
        #expect(zip(after, after.dropFirst()).allSatisfy { $0 <= $1 })
        #expect(harness.seeks.isEmpty)
        await session.shutdown()
    }

    /// The first frame has none before it: it shows again.
    @Test func backFromTheFirstFrameShowsItAgain() async throws {
        let harness = Harness(media: MockMedia(duration: 1))
        try await harness.start(paused: true)
        try #require(await harness.wait { harness.restarts == 1 })
        try await stepBack(harness)
        #expect(harness.shownIndex == 0)
        #expect(harness.shownGeneration == 2)
        #expect(harness.session.state == .ready, "Paused since the load")
        await harness.session.shutdown()
    }

    /// Back from a keyframe (frame 10) decodes from the one before; forward crosses it again from the queue.
    @Test func stepsAcrossAKeyframe() async throws {
        let harness = Harness(media: MockMedia(duration: 1))
        try await harness.session.attach(PresentationSurface(NSObject()))
        let url = try #require(URL(string: "mock://clip"))
        try await harness.player.execute(.load, LoadRequest(url, paused: true, start: MediaTime(value: 10, timescale: 30)))
        try #require(await harness.wait { harness.restarts == 1 })
        #expect(harness.shownIndex == 10)
        try await stepBack(harness)
        #expect(harness.shownIndex == 9)
        #expect(harness.runtime.renders.snapshot.last { $0.generation == harness.shownGeneration - 1 }?.pts.nanoseconds == Self.frame(10))
        try await stepForward(to: 10, harness)
        await harness.session.shutdown()
    }

    /// At `ended` a forward step only pauses; a back step shows the frame before the last.
    @Test func stepsAtTheEnd() async throws {
        let harness = Harness(media: MockMedia(duration: 0.5))
        let session = harness.session
        try await harness.start()
        try #require(await harness.wait { session.state == .ended })
        #expect(harness.shownIndex == 14)
        let events = harness.events.count
        try await harness.player.execute(.frameStep, .forward)
        #expect(session.state == .ended)
        #expect(harness.events.count == events)

        try await stepBack(harness)
        #expect(session.state == .paused)
        #expect(harness.shownIndex == 13)
        await session.shutdown()
    }

    /// Forward from the last frame keeps it on screen in the current generation: stepping back and redrawing still work.
    @Test func forwardFromTheLastFrameKeepsIt() async throws {
        let harness = Harness(media: MockMedia(duration: 0.5))
        let session = harness.session
        try await harness.start(paused: true)
        try #require(await harness.wait { harness.restarts == 1 })
        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(value: 13, timescale: 30)))
        try #require(await harness.wait { harness.restarts == 2 && harness.shownIndex == 13 })
        try await stepForward(to: 14, harness)

        // No frame after it: whether or not its end is known yet, the step leaves it.
        let events = harness.events.count
        try await harness.player.execute(.frameStep, .forward)
        try await Task.sleep(for: .milliseconds(50))
        #expect(harness.events.count == events)
        #expect(session.state == .ready)
        let renders = harness.renders
        try harness.player.set(.videoRotate, to: 90)
        #expect(await harness.wait { harness.renders > renders }, "The current generation has a frame to draw again")
        #expect(harness.shownIndex == 14)
        #expect(harness.positionIndex == 14)

        try await stepBack(harness)
        #expect(harness.shownIndex == 13)
        await session.shutdown()
    }

    /// While a seek is in progress a step only pauses.
    @Test func stepDuringASeekOnlyPauses() async throws {
        let harness = Harness(media: MockMedia(duration: 1.5))
        let session = harness.session
        try await harness.start()
        try #require(await harness.wait { session.state == .playing })
        let seeks = harness.seeks.count
        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 0.5)))
        #expect(session.state == .seeking)
        try await harness.player.execute(.frameStep, .forward)
        #expect(harness.player.value(of: .playbackPaused))
        #expect(harness.seeks.count == seeks + 1)
        try #require(await harness.wait { session.state == .paused })
        #expect(harness.shownIndex == 15, "The seek's frame")
        #expect(harness.seeks.count == seeks + 1)
        await session.shutdown()
    }

    /// Without video (mpv does not step audio) a step only pauses.
    @Test func audioOnlyOnlyPauses() async throws {
        let harness = Harness(media: MockMedia(duration: 1, hasVideo: false), withDisplay: false)
        let session = harness.session
        try await harness.start()
        try #require(await harness.wait { session.state == .playing })
        try await harness.player.execute(.frameStep, .forward)
        try await harness.player.execute(.frameStep, .backward)
        #expect(harness.player.value(of: .playbackPaused))
        #expect(session.state == .paused)
        #expect(harness.seeks.isEmpty)
        await session.shutdown()
    }

    /// Without a display no video decodes, so as without video a step only pauses.
    @Test func withoutADisplayOnlyPauses() async throws {
        let harness = Harness(media: MockMedia(duration: 1), withDisplay: false)
        try await harness.start()
        try #require(await harness.wait { harness.session.state == .playing })
        try await harness.player.execute(.frameStep, .forward)
        #expect(harness.session.state == .paused)
        #expect(harness.seeks.isEmpty)
        await harness.session.shutdown()
    }

    /// A held key never builds a backlog: while the Render thread cannot take frames, at most `FrameSteps.maxPending`
    /// steps wait, so releasing the key steps at most one frame further than the one in progress.
    @Test func atMostOneStepWaitsBeyondTheOneInProgress() async throws {
        let harness = Harness(media: MockMedia(duration: 1))
        try await harness.start(paused: true)
        try #require(await harness.wait { harness.restarts == 1 && harness.shownIndex == 0 })
        let presenter = try #require(harness.presenters.last)
        let gate = MockGate()
        presenter.vsyncGate.withLock { $0 = gate }

        // The first step starts vsync, which the gate holds before the step is taken.
        try await harness.player.execute(.frameStep, .forward)
        try #require(await harness.wait { gate.arrivals.load(ordering: .relaxed) > 0 })
        for _ in 0..<5 {
            try await harness.player.execute(.frameStep, .forward)
        }
        presenter.vsyncGate.withLock { $0 = nil }
        gate.open()
        #expect(await harness.wait { harness.shownIndex == 2 && harness.positionIndex == 2 })
        try await Task.sleep(for: .milliseconds(100))
        #expect(harness.shownIndex == 2)
        #expect(harness.positionIndex == 2)
        #expect(harness.seeks.isEmpty)
        await harness.session.shutdown()
    }

    /// `play` drops the steps not taken yet: playback continues from the frame on screen.
    @Test func playCancelsWaitingSteps() async throws {
        let harness = Harness(media: MockMedia(duration: 1))
        try await harness.start(paused: true)
        try #require(await harness.wait { harness.restarts == 1 && harness.shownIndex == 0 })
        let presenter = try #require(harness.presenters.last)
        let gate = MockGate()
        presenter.vsyncGate.withLock { $0 = gate }

        try await harness.player.execute(.frameStep, .forward)
        try #require(await harness.wait { gate.arrivals.load(ordering: .relaxed) > 0 })
        try await harness.player.execute(.frameStep, .forward)
        // Play and pause again before the Render thread runs: no step is left to take.
        try await harness.player.execute(.play)
        try await harness.player.execute(.pause)
        presenter.vsyncGate.withLock { $0 = nil }
        gate.open()
        try await Task.sleep(for: .milliseconds(100))
        #expect(harness.shownIndex == 0)
        #expect(harness.session.position.nanoseconds < Self.frame(1), "At most the instant audio may have run")
        await harness.session.shutdown()
    }

    /// Vsync throttled (occluded window): the stall fallback's catch-up takes the steps, and the position follows them.
    /// On a virtual host clock the display wait limit passes in host time.
    @Test func stepsWithoutVSync() async throws {
        let harness = Harness(vsyncInterval: ThrottledDisplayTests.throttled, hostClock: ManualHostClock())
        try await harness.start(paused: true)
        try #require(await harness.advance { harness.restarts == 1 })
        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 0.4), mode: .keyframe))
        try #require(await harness.advance { harness.restarts == 2 })
        #expect(harness.positionIndex == 10, "The keyframe")

        for index in Int64(11)...13 {
            try await harness.player.execute(.frameStep, .forward)
            try #require(await harness.advance { harness.positionIndex == index })
        }
        #expect(harness.seeks.count == 1, "Only the seek")

        let restarts = harness.restarts
        try await harness.player.execute(.frameStep, .backward)
        #expect(harness.seeks.last?.nanoseconds == Self.frame(13), "From the frame the last step chose")
        try #require(await harness.advance { harness.restarts == restarts + 1 })
        #expect(harness.positionIndex == 12)
        await harness.session.shutdown()
    }

    /// Paused, audio stops taking samples, so its packets fill their ring and the Demux thread stops reading: a step
    /// past what was read seeks instead of waiting for a frame that cannot come. Small rings make it come early.
    @Test func stepsPastWhatWasReadSeek() async throws {
        let harness = Harness(media: MockMedia(duration: 4)) {
            $0.packetCapacity = 32
            $0.packetReadahead = 16
            $0.packetLowWater = 8
        }
        try await harness.start(paused: true)
        try #require(await harness.wait { harness.restarts == 1 && harness.shownIndex == 0 })
        for index in Int64(1)...60 {
            try await harness.player.execute(.frameStep, .forward)
            try #require(await harness.wait { harness.shownIndex == index && harness.positionIndex == index })
            try #require(await harness.wait { harness.session.state == .ready })
        }
        #expect(!harness.seeks.isEmpty, "The audio packets bound the frames read ahead")
        #expect(harness.seeks.count < 10, "Steps after the seek take queued frames again")
        // The audio packet ring may be full of the last generation's packets; the seek drops them.
        try await stepBack(harness)
        #expect(harness.shownIndex == 59)
        await harness.session.shutdown()
    }

    /// The stall check cannot see a frame still decoding, which the Render thread may take before the seek reads the
    /// frame on screen: the seek waits for the Render thread, then steps once from the frame the steps reached. With the
    /// rings of `stepsPastWhatWasReadSeek` the Demux thread stops after 36 video packets, so packet 36 is the last.
    @Test func stalledStepsSeekAfterTheRenderThread() async throws {
        let decodeGate = MockGate()
        let decoder = MockVideoDecoderFactory(id: "mock-hw", decodeGate: (packet: 36, gate: decodeGate))
        let harness = Harness(media: MockMedia(duration: 4), videoDecoders: [decoder]) {
            $0.packetCapacity = 32
            $0.packetReadahead = 16
            $0.packetLowWater = 8
        }
        try await harness.start(paused: true)
        try #require(await harness.wait { harness.restarts == 1 && harness.shownIndex == 0 })
        for index in Int64(1)...33 {
            try await stepForward(to: index, harness)
        }
        // Frame 34 is queued, and the decoder holds packet 36 (frame 35).
        try #require(await harness.wait { decodeGate.arrivals.load(ordering: .relaxed) > 0 })
        let presenter = try #require(harness.presenters.last)
        let first = MockGate()
        presenter.vsyncGate.withLock { $0 = first }
        try await harness.player.execute(.frameStep, .forward)
        try await harness.player.execute(.frameStep, .forward)
        try #require(await harness.wait { first.arrivals.load(ordering: .relaxed) > 0 })

        // One vsync takes the first step; the next waits at the gate with the second step stalled. The main actor does
        // not yield meanwhile, so the monitor sees the stall only then.
        let second = MockGate()
        presenter.vsyncGate.withLock { $0 = second }
        first.open()
        let deadline = ContinuousClock.now + .seconds(5)
        while second.arrivals.load(ordering: .relaxed) == 0, ContinuousClock.now < deadline {
            usleep(1000)
        }
        try #require(harness.shownIndex == 34)
        let pipeline = try #require(harness.session.pipeline)
        try #require(await harness.wait { !pipeline.hasPendingFrameSteps }, "The monitor cancels the stalled step")
        #expect(harness.seeks.isEmpty, "The seek waits for the Render thread")

        decodeGate.open()
        presenter.vsyncGate.withLock { $0 = nil }
        second.open()
        try #require(await harness.wait { harness.restarts == 2 && harness.shownIndex == 35 && harness.positionIndex == 35 })
        #expect(harness.seeks == [MediaTime(nanoseconds: Self.frame(34))], "From the frame the first step reached")
        try await Task.sleep(for: .milliseconds(100))
        #expect(harness.shownIndex == 35)
        #expect(harness.seeks.count == 1)
        await harness.session.shutdown()
    }

    /// A decoder reset before the step's frame decodes again with the same landing; an exact seek to the position, still
    /// at the shown frame, would lose the step.
    @Test func decoderResetDuringAStepKeepsItsLanding() async throws {
        // Loading at frame 9 decodes packets 1...14 (frames 0...8 lead to it; 9...13 fill the queue), or one more if the
        // display takes frame 9 early. A back step decodes from frame 0 again, so packet 17 is its frame 1 or 2.
        let decoder = MockVideoDecoderFactory(id: "hw", resetsAtPackets: [17])
        let harness = Harness(media: MockMedia(duration: 1), videoDecoders: [decoder])
        try await harness.session.attach(PresentationSurface(NSObject()))
        let url = try #require(URL(string: "mock://clip"))
        try await harness.player.execute(.load, LoadRequest(url, paused: true, start: MediaTime(value: 9, timescale: 30)))
        try #require(await harness.wait { harness.restarts == 1 })
        #expect(harness.shownIndex == 9)
        try await Task.sleep(for: .milliseconds(50))
        try #require(decoder.counters.resets.load(ordering: .relaxed) == 0)

        try await stepBack(harness)
        #expect(decoder.counters.resets.load(ordering: .relaxed) == 1)
        #expect(harness.shownIndex == 8)
        #expect(harness.positionIndex == 8)
        #expect(harness.session.activeComponents.videoDecoder == "hw", "Reset, not replaced")
        await harness.session.shutdown()
    }
}

extension Harness {
    /// Targets of the `seek` events, in order.
    var seeks: [MediaTime] {
        events.compactMap { if case .seek(let target) = $0 { target } else { nil } }
    }

    var restarts: Int { events.count { $0 == .playbackRestart } }

    /// Index at 30 fps of the frame rendered last.
    var shownIndex: Int64 {
        Self.index(MediaTime(nanoseconds: runtime.renders.lastPTS.load(ordering: .acquiring)))
    }

    /// Index at 30 fps of the frame whose PTS `playback.position` is, or -1 if it is between frames (e.g. paused while
    /// playing).
    var positionIndex: Int64 {
        let position = player.value(of: .playbackPosition)
        let index = Self.index(position)
        return MediaTime(value: index, timescale: 30).nanoseconds == position.nanoseconds ? index : -1
    }

    /// Index at 30 fps of the frame at `time`, rounded: PTS in nanoseconds are rounded too.
    static func index(_ time: MediaTime) -> Int64 {
        time.converted(to: 30).value
    }

    var shownGeneration: UInt32 { runtime.renders.lastGeneration.load(ordering: .acquiring) }
}
