@_spi(Benchmark) @testable import FlowEngine
import CoreVideo
import FlowMedia
import FlowModuleAPI
import FlowTestSupport
import Synchronization
import Testing

private func ms(_ value: Double) -> Int64 { Int64(value * 1_000_000) }

/// docs/architecture/engine.md#clock-and-av-sync: `SyncController` is the clock's only writer; on a virtual host clock.
struct SyncControllerTests {
    let host = ManualHostClock()
    let shared = PlaybackAtomics(statistics: PlaybackStatistics())
    let clock: PlaybackClock
    let sync: SyncController
    let writer: FrameQueueWriter

    init() {
        clock = PlaybackClock(hostClock: host)
        sync = SyncController(clock: clock, shared: shared)
        writer = FrameQueueWriter(queue: FrameQueue(capacity: 16), shared: shared, sync: sync)
    }

    /// Starts the next generation at `target` (milliseconds) as `MediaPipeline.seek` does.
    func seek(to target: Double, exact: Bool = false) -> Generation {
        let generation = shared.beginGeneration(seekingTo: ms(target), landing: exact ? .exact : .keyframe)
        sync.hold(at: ms(target))
        return generation
    }

    /// Queues the generation's first frame at `pts` (milliseconds).
    func queueFrame(at pts: Double, generation: Generation) throws {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &buffer)
        let frame = try VideoFrame(
            pixelBuffer: #require(buffer), pts: MediaTime(nanoseconds: ms(pts)), duration: MediaTime(value: 1, timescale: 30),
            color: .bt709, geometry: .identity, generation: generation.rawValue
        )
        writer.push(frame, seek: SeekEpoch(generation: generation, target: ms(pts), landing: .keyframe))
    }

    /// The Render thread's view: tries to start a stopped clock, as each vsync does.
    func displayVSync(_ generation: Generation) -> Bool {
        sync.displayFoundClockStopped(clock.snapshot(), generation: generation)
    }

    /// Paused, a generation's first frame holds the clock where the generation starts before the Render thread can take
    /// it: once the frame is drawn the monitor may report the restart and publish the clock. A thread spinning on the queue
    /// reads the clock as soon as each generation's frame appears.
    @Test(.timeLimit(.minutes(1))) func clockHoldsAtTheFirstFrameBeforeItIsQueued() throws {
        shared.setTracks(video: true, audio: false)
        let queue = writer.queue
        let clock = clock
        let generations = 2000
        let mismatches = Atomic<Int>(0)
        let consumer = Thread {
            for _ in 0..<generations {
                var frame = queue.peek()
                while frame == nil {
                    frame = queue.peek()
                }
                if let frame, clock.anchor().media != frame.pts.nanoseconds { mismatches.wrappingAdd(1, ordering: .relaxed) }
                _ = queue.pop()
            }
        }
        consumer.start()
        for index in 0..<generations {
            // A keyframe seek lands on the frame before the target, so the hold moves the clock from the target to it.
            let generation = seek(to: Double(index * 100 + 40))
            try queueFrame(at: Double(index * 100 + 33), generation: generation)
            while !queue.isEmpty {}
        }
        #expect(mismatches.load(ordering: .relaxed) == 0)
    }

    /// Paused, the clock holds at a generation's first frame before the frame counts as queued: once it does, the monitor
    /// may report the restart (after `displayWaitLimit` without a draw) and publish the clock. A thread spinning on the
    /// progress reads the clock as soon as each generation's frame counts as queued.
    @Test(.timeLimit(.minutes(1))) func clockHoldsAtTheFirstFrameBeforeItCountsAsQueued() throws {
        shared.setTracks(video: true, audio: false)
        let shared = shared
        let clock = clock
        let generations = 2000
        let checked = Atomic<Int>(0)
        let mismatches = Atomic<Int>(0)
        // Before the thread starts: the first seek may come before it runs.
        let initial = shared.currentGeneration
        let monitor = Thread {
            var generation = initial
            for index in 0..<generations {
                generation = generation.next
                while shared.currentGeneration != generation || !shared.progress().videoQueued {}
                if clock.anchor().media != ms(Double(index * 100 + 33)) { mismatches.wrappingAdd(1, ordering: .relaxed) }
                checked.store(index + 1, ordering: .releasing)
            }
        }
        monitor.start()
        for index in 0..<generations {
            let generation = seek(to: Double(index * 100 + 40))
            try queueFrame(at: Double(index * 100 + 33), generation: generation)
            while checked.load(ordering: .acquiring) <= index {}
            _ = writer.queue.pop()
        }
        #expect(mismatches.load(ordering: .relaxed) == 0)
    }

    /// Paused, a rate change writes nothing to the held clock, so it never makes a first frame's hold fail, which is not
    /// tried again. The control plane changes the rate while a decode thread queues each generation's first frame.
    @Test(.timeLimit(.minutes(1))) func pausedRateChangesLeaveTheFirstFrameHold() {
        shared.setTracks(video: true, audio: false)
        let shared = shared
        let sync = sync
        let clock = clock
        let generations = 2000
        let sought = Atomic<Int>(0)
        let checked = Atomic<Int>(0)
        let mismatches = Atomic<Int>(0)
        let decoder = Thread {
            for index in 0..<generations {
                while sought.load(ordering: .acquiring) <= index {}
                let first = ms(Double(index * 100 + 33))
                sync.videoQueued(shared.currentGeneration, firstPTS: first)
                if clock.anchor().media != first { mismatches.wrappingAdd(1, ordering: .relaxed) }
                checked.store(index + 1, ordering: .releasing)
            }
        }
        decoder.start()
        var rate = 1.0
        for index in 0..<generations {
            _ = seek(to: Double(index * 100 + 40))
            sought.store(index + 1, ordering: .releasing)
            while checked.load(ordering: .acquiring) <= index {
                rate = rate == 1 ? 2 : 1
                sync.setRate(rate)
            }
        }
        #expect(mismatches.load(ordering: .relaxed) == 0)
    }

    /// A rate change on a stopped clock returns while another write holds the writer flag, which it would otherwise keep
    /// from a concurrent `trySet`.
    @Test func rateChangeOnAStoppedClockTakesNoWriterFlag() {
        _ = seek(to: 400)
        let clock = clock
        let returned = DispatchSemaphore(value: 0)
        var waited = DispatchTimeoutResult.timedOut
        clock.update { _ in
            Thread {
                clock.changeRate(to: 2)
                returned.signal()
            }.start()
            waited = returned.wait(timeout: .now() + 5)
            return nil
        }
        #expect(waited == .success)
    }

    /// `PlayerSession` pauses before a paused seek's hold, not after it: the first frame's hold (`videoQueued`) reads the
    /// clock's version after the seek's hold and does not try again, so a write in between leaves the clock at the target.
    @Test func firstFrameHoldSurvivesAPauseBeforeTheSeekOnly() {
        let firstFrameHold = { (version: ClockVersion) in
            clock.trySet(ClockAnchor(hostTime: host.now(), media: ms(333), rate: 0), since: version)
        }
        sync.pause()
        _ = seek(to: 400)
        #expect(firstFrameHold(clock.currentVersion), "Paused before the seek")

        _ = seek(to: 400)
        let version = clock.currentVersion
        sync.pause()
        #expect(!firstFrameHold(version), "Paused after the seek's hold")
        #expect(clock.anchor().media == ms(400))
    }

    @Test func playStartsVideoOnlyOnHostTimeAtTheFrameShown() throws {
        shared.setTracks(video: true, audio: false)
        let generation = seek(to: 400)
        try queueFrame(at: 333, generation: generation)
        sync.play()
        #expect(clock.anchor() == ClockAnchor(hostTime: host.now(), media: ms(333), rate: 1), "A keyframe seek starts at the frame")
    }

    @Test func theDisplayStartsTheClockOnceVideoIsReady() throws {
        shared.setTracks(video: true, audio: false)
        let generation = seek(to: 1000, exact: true)
        sync.play()
        #expect(!clock.anchor().isRunning, "Waits for the first frame")
        #expect(displayVSync(generation))
        #expect(!clock.anchor().isRunning)

        try queueFrame(at: 1000, generation: generation)
        #expect(displayVSync(generation))
        #expect(clock.anchor().isRunning)
        #expect(clock.media(at: host.now()) == ms(1000))
    }

    @Test func resumeContinuesWhereThePauseStopped() throws {
        shared.setTracks(video: true, audio: false)
        let generation = seek(to: 400)
        try queueFrame(at: 333, generation: generation)
        sync.play()
        host.advance(milliseconds: 500)
        sync.pause()
        #expect(clock.media(at: host.now()) == ms(833))
        host.advance(milliseconds: 500)
        sync.play()
        #expect(clock.media(at: host.now()) == ms(833), "Not the generation's start again")
    }

    @Test func audioDrivesUntilItHasPlayedOut() throws {
        shared.setTracks(video: true, audio: true)
        let generation = seek(to: 0, exact: true)
        try queueFrame(at: 0, generation: generation)
        sync.play()
        #expect(!clock.anchor().isRunning, "The first samples start the clock")
        #expect(displayVSync(generation))
        #expect(!clock.anchor().isRunning)

        shared.audioDrained.set(generation)
        #expect(sync.driver(in: generation) == .host)
        #expect(displayVSync(generation))
        #expect(clock.anchor().isRunning, "Without audio left the display starts it on host time")
    }

    @Test func aPauseWinsOverAudioThatReadTheClockBefore() {
        shared.setTracks(video: false, audio: true)
        let generation = seek(to: 0, exact: true)
        sync.play()
        sync.audioHeard(0, at: host.now(), generation: generation, resync: false, since: clock.currentVersion)
        #expect(clock.anchor().isRunning)
        host.advance(milliseconds: 100)

        // An audio pull reads the version, then the control plane pauses before the pull writes.
        let version = clock.currentVersion
        sync.pause()
        sync.audioHeard(ms(120), at: host.now(), generation: generation, resync: true, since: version)
        #expect(!clock.anchor().isRunning)
        #expect(clock.media(at: host.now()) == ms(100))
    }

    /// The first samples start the clock where they are heard, one output latency ahead; until then the clock reads early,
    /// but the position never goes before where the generation starts.
    @Test func positionStaysAtTheStartUntilTheFirstAudioIsHeard() {
        shared.setTracks(video: false, audio: true)
        let generation = seek(to: 1000, exact: true)
        sync.play()
        sync.audioHeard(ms(1000), at: host.now().advanced(by: ms(200)), generation: generation, resync: false, since: clock.currentVersion)
        #expect(sync.position == MediaTime(nanoseconds: ms(1000)))

        host.advance(milliseconds: 100)
        sync.pause()
        #expect(sync.position == MediaTime(nanoseconds: ms(1000)))
    }

    @Test func aSeekWinsOverAStaleUnderrunHold() {
        shared.setTracks(video: false, audio: true)
        let generation = seek(to: 0, exact: true)
        sync.play()
        sync.audioHeard(0, at: host.now(), generation: generation, resync: false, since: clock.currentVersion)
        let version = clock.currentVersion
        _ = seek(to: 5000, exact: true)
        sync.audioStopped(at: host.now(), media: ms(10), generation: generation, since: version)
        #expect(clock.media(at: host.now()) == ms(5000))
    }

    @Test func pausedKeyframeSeekHoldsAtTheFrameQueued() throws {
        shared.setTracks(video: true, audio: true)
        let generation = seek(to: 400)
        try queueFrame(at: 333, generation: generation)
        #expect(clock.anchor() == ClockAnchor(hostTime: clock.anchor().hostTime, media: ms(333), rate: 0))
    }

    @Test func pausedSeekLeavesAClockThatRanAlone() throws {
        shared.setTracks(video: true, audio: false)
        let generation = seek(to: 400)
        try queueFrame(at: 333, generation: generation)
        sync.play()
        host.advance(milliseconds: 100)
        sync.pause()
        // A frame queued late in the generation, e.g. after a reset, does not move a clock that ran.
        sync.videoQueued(generation, firstPTS: ms(333))
        #expect(clock.media(at: host.now()) == ms(433))
    }

    /// docs/architecture/engine.md#frame-stepping: a forward step holds the clock at its frame, which becomes where playback starts.
    @Test func aStepHoldsTheClockAndSetsTheResumePoint() throws {
        shared.setTracks(video: true, audio: true)
        let generation = seek(to: 400)
        try queueFrame(at: 333, generation: generation)
        #expect(shared.startTime(of: generation) == ms(333), "The frame queued first")
        #expect(sync.stepped(to: ms(366), generation: generation, since: clock.currentVersion))
        #expect(clock.anchor() == ClockAnchor(hostTime: host.now(), media: ms(366), rate: 0))
        #expect(shared.resumePoint.pts(in: generation) == ms(366))
        #expect(shared.startTime(of: generation) == ms(366), "The resume point first")
        #expect(shared.startTime(of: generation.next) == nil)
        // A frame queued late does not move the held clock.
        sync.videoQueued(generation, firstPTS: ms(333))
        #expect(clock.anchor().media == ms(366))
    }

    @Test(arguments: [false, true])
    func playAfterAStepStartsAtTheResumePoint(clockRan: Bool) throws {
        shared.setTracks(video: true, audio: false)
        let generation = seek(to: 400)
        try queueFrame(at: 333, generation: generation)
        if clockRan {
            sync.play()
            host.advance(milliseconds: 100)
            sync.pause()
        }
        host.advance(milliseconds: 500)
        #expect(sync.stepped(to: ms(466), generation: generation, since: clock.currentVersion))
        sync.play()
        #expect(clock.anchor() == ClockAnchor(hostTime: host.now(), media: ms(466), rate: 1))
    }

    /// The Render thread read the clock's version before deciding to step; a seek or play after that wins.
    @Test func aSeekOrPlayAfterTheVersionReadFailsTheStep() throws {
        shared.setTracks(video: true, audio: false)
        let generation = seek(to: 400)
        try queueFrame(at: 333, generation: generation)

        var version = clock.currentVersion
        let next = seek(to: 1000, exact: true)
        #expect(!sync.stepped(to: ms(366), generation: generation, since: version))
        #expect(clock.anchor().media == ms(1000))
        #expect(shared.resumePoint.load().generation == 0)

        try queueFrame(at: 1000, generation: next)
        version = clock.currentVersion
        sync.play()
        #expect(!sync.stepped(to: ms(1033), generation: next, since: version), "The host driver started the clock")
        #expect(clock.anchor().isRunning)

        // With audio the play writes no clock, but playback runs, so a step would stop it.
        shared.setTracks(video: true, audio: true)
        #expect(!sync.stepped(to: ms(1033), generation: next, since: clock.currentVersion))
        #expect(shared.resumePoint.load().generation == 0)
    }

    @Test func rateChangeKeepsMediaTimeContinuous() throws {
        shared.setTracks(video: true, audio: false)
        let generation = seek(to: 0, exact: true)
        try queueFrame(at: 0, generation: generation)
        sync.play()
        host.advance(milliseconds: 100)
        sync.setRate(2)
        #expect(clock.media(at: host.now()) == ms(100))
        host.advance(milliseconds: 100)
        #expect(clock.media(at: host.now()) == ms(300))
    }

    /// A rate changed while the clock is held is the one it starts at.
    @Test func rateChangedWhileHeldTakesEffectAtTheStart() throws {
        shared.setTracks(video: true, audio: false)
        let generation = seek(to: 0, exact: true)
        try queueFrame(at: 0, generation: generation)
        sync.setRate(2)
        #expect(clock.anchor().rate == 0)
        sync.play()
        host.advance(milliseconds: 100)
        #expect(clock.media(at: host.now()) == ms(200))
    }

    /// Playing, a rate change writes the stopped clock, so a host start that read the old rate before it fails and the
    /// next vsync starts the clock at the new rate.
    @Test func aHostStartThatReadTheOldRateFails() throws {
        shared.setTracks(video: true, audio: false)
        let generation = seek(to: 1000, exact: true)
        sync.play()
        try queueFrame(at: 1000, generation: generation)
        // The Render thread read the stopped clock and the rate, then the control plane changes the rate.
        let snapshot = clock.snapshot()
        let staleStart = ClockAnchor(hostTime: host.now(), media: ms(1000), rate: shared.rate)
        sync.setRate(2)
        #expect(!clock.trySet(staleStart, since: snapshot.version))
        #expect(!clock.anchor().isRunning)

        #expect(displayVSync(generation))
        #expect(clock.anchor() == ClockAnchor(hostTime: host.now(), media: ms(1000), rate: 2))
    }
}

/// `FrameQueueWriter` publishes each generation's first frame and end, after `VideoFrameSink` and `SeekLandingFilter`
/// filtered the frames.
struct FrameQueueWriterTests {
    let shared = PlaybackAtomics(statistics: PlaybackStatistics())
    let queue = FrameQueue(capacity: 16)
    let sink: VideoFrameSink<SeekLandingFilter<FrameQueueWriter>>

    init() {
        shared.setTracks(video: true, audio: false)
        let sync = SyncController(clock: PlaybackClock(hostClock: ManualHostClock()), shared: shared)
        sink = VideoFrameSink(writer: SeekLandingFilter(writer: FrameQueueWriter(queue: queue, shared: shared, sync: sync)), shared: shared)
    }

    func ended(_ generation: Generation) -> Bool {
        shared.videoEnded.isSet(for: generation)
    }

    func frame(_ index: Int64, generation: Generation) throws -> VideoFrame {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &buffer)
        return try VideoFrame(
            pixelBuffer: #require(buffer), pts: MediaTime(value: index, timescale: 30), duration: MediaTime(value: 1, timescale: 30),
            color: .bt709, geometry: .identity, generation: generation.rawValue
        )
    }

    @Test func exactSeekPublishesTheFrameAtTheTarget() throws {
        let generation = shared.beginGeneration(seekingTo: MediaTime(value: 10, timescale: 30).nanoseconds, landing: .exact)
        for index in Int64(8)...11 { try sink.push(frame(index, generation: generation)) }
        #expect(queue.count == 2, "Frames before the target are dropped")
        #expect(shared.progress().videoQueued)
        #expect(shared.startTime(of: generation) == MediaTime(value: 10, timescale: 30).nanoseconds)
        #expect(!ended(generation))
        sink.finish(generation: generation)
        #expect(ended(generation))
    }

    @Test func aTargetPastTheLastFrameQueuesTheHeldFrameBeforeTheEnd() throws {
        let generation = shared.beginGeneration(seekingTo: MediaTime(value: 20, timescale: 30).nanoseconds, landing: .exact)
        try sink.push(frame(15, generation: generation))
        #expect(queue.isEmpty)
        sink.finish(generation: generation)
        #expect(queue.count == 1)
        #expect(shared.startTime(of: generation) == MediaTime(value: 20, timescale: 30).nanoseconds, "The exact target")
        #expect(shared.videoFirstPTS.load(ordering: .relaxed) == MediaTime(value: 15, timescale: 30).nanoseconds)
        #expect(ended(generation))
    }

    func time(_ index: Int64) -> Int64 {
        MediaTime(value: index, timescale: 30).nanoseconds
    }

    /// PTS of the frames queued, in nanoseconds.
    var queued: [Int64] {
        (0..<queue.count).compactMap { queue.peek($0)?.pts.nanoseconds }
    }

    /// `frame-step -1` (docs/architecture/engine.md#frame-stepping): the frame before the one shown, with the clock at its PTS.
    @Test func frameBeforeShowsTheFrameBeforeTheTarget() throws {
        let generation = shared.beginGeneration(seekingTo: time(10), landing: .frameBefore)
        for index in Int64(7)...11 { try sink.push(frame(index, generation: generation)) }
        #expect(queued == [9, 10, 11].map(time), "Frame 9, then the shown frame and the next")
        #expect(shared.startTime(of: generation) == time(9), "The frame, not the target")
    }

    /// The shown frame is the first: it shows again.
    @Test func frameBeforeTheFirstFrameShowsItAgain() throws {
        let generation = shared.beginGeneration(seekingTo: 0, landing: .frameBefore)
        for index in Int64(0)...2 { try sink.push(frame(index, generation: generation)) }
        #expect(queued == [0, 1, 2].map(time))
        #expect(shared.startTime(of: generation) == 0)
    }

    /// A target between frames (VFR): the last frame before it, though no frame starts at the target.
    @Test func frameBeforeATargetBetweenFrames() throws {
        let generation = shared.beginGeneration(seekingTo: time(10) - 1, landing: .frameBefore)
        for index in Int64(8)...10 { try sink.push(frame(index, generation: generation)) }
        #expect(queued == [9, 10].map(time))
    }

    /// `frame-step`: the first frame after the one shown, with the clock at its PTS.
    @Test func frameAfterShowsTheFrameAfterTheTarget() throws {
        let generation = shared.beginGeneration(seekingTo: time(10), landing: .frameAfter)
        for index in Int64(8)...12 { try sink.push(frame(index, generation: generation)) }
        #expect(queued == [11, 12].map(time), "The target's frame and those before it are dropped")
        #expect(shared.startTime(of: generation) == time(11))
    }

    /// The shown frame is the last: it shows again at the end, so the generation has a frame.
    @Test func frameAfterTheLastFrameShowsItAgain() throws {
        let generation = shared.beginGeneration(seekingTo: time(14), landing: .frameAfter)
        for index in Int64(10)...14 { try sink.push(frame(index, generation: generation)) }
        #expect(queue.isEmpty)
        sink.finish(generation: generation)
        #expect(queued == [14].map(time))
        #expect(shared.startTime(of: generation) == time(14))
        #expect(ended(generation))
    }

    /// `VideoFrameSink` drops a stale frame before `SeekLandingFilter` sees it, so it does not release the held frame.
    @Test func aStaleFrameLeavesTheHeldFrame() throws {
        let generation = shared.beginGeneration(seekingTo: time(10), landing: .exact)
        try sink.push(frame(9, generation: generation))
        try sink.push(frame(12, generation: Generation(generation.rawValue - 1)))
        #expect(queue.isEmpty)
        sink.finish(generation: generation)
        #expect(queued == [9].map(time))
    }

    /// A seek resets the decode thread, which drops the held frame.
    @Test func resetDropsTheHeldFrame() throws {
        let generation = shared.beginGeneration(seekingTo: time(10), landing: .exact)
        try sink.push(frame(9, generation: generation))
        sink.reset()
        sink.finish(generation: generation)
        #expect(queue.isEmpty)
        #expect(ended(generation))
    }

    /// The filter judges by the seek it is given, whichever stage hands it the frame.
    @Test func landingFilterWritesFromTheLanding() throws {
        let filter = sink.writer
        let seek = SeekEpoch(generation: shared.seek.generation, target: time(10), landing: .frameAfter)
        for index in Int64(9)...11 { try filter.push(frame(index, generation: seek.generation), seek: seek) }
        #expect(queued == [11].map(time))
    }

    /// The queue was sized for every burst; a frame past it is dropped and counted.
    @Test func aFullQueueCountsTheOverflow() throws {
        let generation = shared.beginGeneration(seekingTo: 0, landing: .keyframe)
        for index in Int64(0)...Int64(queue.capacity) { try sink.push(frame(index, generation: generation)) }
        #expect(queue.count == queue.capacity)
        #expect(shared.statistics.framesOverflowed.load(ordering: .relaxed) == 1)
    }

    @Test(arguments: [(SeekLanding.keyframe, Int64(8)), (.exact, 10), (.frameBefore, 9), (.frameAfter, 11)])
    func clockStartsWhereTheLandingSays(landing: SeekLanding, start: Int64) throws {
        let generation = shared.beginGeneration(seekingTo: time(10), landing: landing)
        #expect(shared.startTime(of: generation) == (landing == .exact ? time(10) : nil), "Unknown before a frame")
        for index in Int64(8)...12 { try sink.push(frame(index, generation: generation)) }
        #expect(shared.startTime(of: generation) == time(start))
    }
}
