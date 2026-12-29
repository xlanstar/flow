@_spi(Benchmark) @testable import FlowEngine
import CoreVideo
import FlowComponents
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import Synchronization
import Testing

struct PlaybackStateMachineTests {
    @Test func followsArchitectureDiagram() {
        var machine = PlaybackStateMachine()
        let steps: [(PlaybackTransition, PlaybackState?)] = [
            (.play, nil),
            (.load, .loading), (.loaded, .ready), (.play, .playing), (.pause, .paused),
            (.seek(paused: true), .seeking), (.seekCompleted, .paused), (.play, .playing), (.reachEnd, .ended),
            (.seek(paused: false), .seeking), (.seekCompleted, .playing), (.fail, .error), (.stop, .idle),
        ]
        for (transition, expected) in steps {
            let before = machine.state
            let applied = machine.apply(transition)
            #expect(applied == (expected != nil), "\(transition) from \(before)")
            #expect(machine.state == (expected ?? before))
        }
    }

    /// A seek completes playing unless paused; paused from `ready`, also through later seeks, it stays `ready`. `play` and
    /// `pause` during the seek change only the state it completes in.
    @Test(arguments: [
        (PlaybackStateMachine.Phase.ready, [PlaybackTransition.seek(paused: true)], PlaybackState.ready),
        (.ready, [.seek(paused: true), .seek(paused: true)], .ready),
        (.paused, [.seek(paused: true)], .paused),
        (.ended, [.seek(paused: true)], .paused),
        (.paused, [.seek(paused: false)], .playing),
        (.playing, [.seek(paused: false), .pause], .paused),
        (.ready, [.seek(paused: true), .pause], .ready),
        (.ready, [.seek(paused: true), .play], .playing),
        (.ready, [.seek(paused: true), .play, .pause], .paused),
    ])
    func seekCompletesInTheResumeState(from phase: PlaybackStateMachine.Phase, transitions: [PlaybackTransition], resume: PlaybackState) {
        var machine = PlaybackStateMachine(phase)
        for transition in transitions {
            let applied = machine.apply(transition)
            #expect(applied && machine.state == .seeking, "\(transition)")
        }
        #expect(machine.isRunning == (resume == .playing))
        let completed = machine.apply(.seekCompleted)
        #expect(completed && machine.state == resume)
    }

    @Test(arguments: [
        (PlaybackStateMachine.Phase.idle, PlaybackTransition.seek(paused: false)),
        (.loading, .play),
        (.paused, .reachEnd),
        (.seeking(resume: .ended), .seekCompleted),
        (.playing, .seekCompleted),
        (.ready, .loaded),
        (.idle, .fail),
    ])
    func rejectsInvalidTransitions(from phase: PlaybackStateMachine.Phase, transition: PlaybackTransition) {
        var machine = PlaybackStateMachine(phase)
        let applied = machine.apply(transition)
        #expect(!applied)
        #expect(machine.phase == phase)
    }
}

struct FrameSelectorTests {
    let buffer: CVPixelBuffer

    init() throws {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        self.buffer = try #require(buffer)
    }

    func frame(_ index: Int, generation: UInt32 = 1) -> VideoFrame {
        VideoFrame(
            pixelBuffer: buffer,
            pts: MediaTime(value: Int64(index), timescale: 30),
            duration: MediaTime(value: 1, timescale: 30),
            color: .bt709,
            geometry: .identity,
            generation: generation
        )
    }

    func queue(_ frames: [VideoFrame]) -> FrameQueue {
        let queue = FrameQueue(capacity: 256)
        for frame in frames { _ = queue.push(frame) }
        return queue
    }

    @Test func showsFirstFrameBeforeClockRuns() {
        var selector = FrameSelector()
        let queue = queue([frame(3), frame(4)])
        let first = selector.select(from: queue, generation: 1, time: 0, running: false, margin: 1_000_000)
        #expect(first)
        #expect(selector.current?.pts == MediaTime(value: 3, timescale: 30))
        let again = selector.select(from: queue, generation: 1, time: 0, running: false, margin: 1_000_000)
        #expect(!again)
    }

    /// docs/architecture/engine.md#clock-and-av-sync: a new generation's first frame is shown even when the clock already ran
    /// past it at the first vsync (the Render thread was late); the next vsync catches up.
    @Test func lateFirstVSyncShowsTheFirstFrame() {
        var selector = FrameSelector()
        let queue = queue((0..<10).map { frame($0) })
        let first = selector.select(from: queue, generation: 1, time: 100_000_000, running: true, margin: 1_000_000)
        #expect(first)
        #expect(selector.current?.pts == .zero)
        #expect(selector.dropped == 0)
        // t = 0.1 s → frame 3; frames 1 and 2 skipped.
        let next = selector.select(from: queue, generation: 1, time: 100_000_000, running: true, margin: 1_000_000)
        #expect(next)
        #expect(selector.current?.pts == MediaTime(value: 3, timescale: 30))
        #expect(selector.dropped == 2)
    }

    @Test func picksNewestDueFrameAndCountsDrops() {
        var selector = FrameSelector()
        let queue = queue((0..<10).map { frame($0) })
        _ = selector.select(from: queue, generation: 1, time: 0, running: true, margin: 1_000_000)
        // t = 0.2 s → frame 6 (6/30 = 0.2); frames 1–5 skipped.
        let changed = selector.select(from: queue, generation: 1, time: 200_000_000, running: true, margin: 1_000_000)
        #expect(changed)
        #expect(selector.current?.pts == MediaTime(value: 6, timescale: 30))
        #expect(selector.dropped == 5)
    }

    @Test func dropsStaleGenerationsAndWaitsForNewOne() {
        var selector = FrameSelector()
        let queue = queue([frame(0), frame(1)])
        _ = selector.select(from: queue, generation: 1, time: 0, running: true, margin: 1_000_000)
        _ = queue.push(frame(40, generation: 2))
        let changed = selector.select(from: queue, generation: 2, time: 0, running: false, margin: 1_000_000)
        #expect(changed)
        #expect(selector.current?.generation == 2)
        #expect(queue.isEmpty)
    }

    @Test func boundaryHysteresisKeepsCadenceUnderJitter() {
        // 30 fps on 60 Hz: every other vsync lands exactly on a frame boundary; ±0.5 ms jitter must not
        // flip between showing a frame early and late.
        var selector = FrameSelector()
        let queue = queue((0..<200).map { frame($0) })
        let vsync: Int64 = 16_666_667
        var changes: [Bool] = []
        for step in 0..<300 {
            let jitter: Int64 = step % 3 == 0 ? 500_000 : -500_000
            changes.append(selector.select(from: queue, generation: 1, time: Int64(step) * vsync + jitter, running: true, margin: vsync / 4))
        }
        // Steady 2:2 cadence: frames change on alternating vsyncs.
        let pattern = changes.dropFirst(2)
        #expect(zip(pattern, pattern.dropFirst()).allSatisfy { $0 != $1 })
    }

    /// docs/architecture/engine.md#frame-stepping: a step takes the next queued frame of the generation shown, whatever the time.
    /// docs/architecture/engine.md#frame-stepping: a step takes the next queued frame of the generation shown, whatever the time.
    @Test func stepTakesTheNextFrameOfTheGeneration() {
        var selector = FrameSelector()
        let queue = queue([frame(0), frame(1), frame(2)])
        #expect(selector.nextStepPTS(in: queue, generation: 1) == nil, "Nothing shown to step from")
        var stepped = selector.step(from: queue, generation: 1)
        #expect(!stepped)
        _ = selector.select(from: queue, generation: 1, time: 0, running: false, margin: 1_000_000)
        #expect(selector.nextStepPTS(in: queue, generation: 1) == MediaTime(value: 1, timescale: 30).nanoseconds)
        stepped = selector.step(from: queue, generation: 1)
        #expect(stepped)
        #expect(selector.current?.pts == MediaTime(value: 1, timescale: 30))
        #expect(selector.currentPTS == MediaTime(value: 1, timescale: 30).nanoseconds)
        #expect(selector.dropped == 0)
        #expect(queue.count == 1)
        // The clock still at frame 0 does not take the frame stepped to back.
        let changed = selector.select(from: queue, generation: 1, time: 0, running: false, margin: 1_000_000)
        #expect(!changed)
        stepped = selector.step(from: queue, generation: 1)
        #expect(stepped)
        stepped = selector.step(from: queue, generation: 1)
        #expect(!stepped, "Empty queue")
        #expect(selector.current?.pts == MediaTime(value: 2, timescale: 30))
    }

    @Test func stepDropsOlderGenerationsAndTakesOnlyTheCurrent() {
        var selector = FrameSelector()
        let queue = queue([frame(0), frame(1, generation: 1)])
        _ = selector.select(from: queue, generation: 1, time: 0, running: false, margin: 1_000_000)
        _ = queue.push(frame(40, generation: 2))
        var stepped = selector.step(from: queue, generation: 2)
        #expect(!stepped, "Generation 2 has no frame shown yet")
        #expect(queue.count == 1, "Frame 1 of generation 1 dropped")
        stepped = selector.step(from: queue, generation: 1)
        #expect(!stepped, "A newer generation's frame stays")
        #expect(queue.count == 1)
        #expect(selector.current?.pts == .zero)
    }
}

struct FramePacingTests {
    /// `display-resample`: p/q refreshes per frame at video speed c, with the link at the top rate over p for whole
    /// refreshes (24 Hz for 23.976p, not 23.976 Hz) and the full range for half ones (3:2 for 23.976p on 60 Hz).
    @Test(arguments: [
        (FrameRate(24), 1.0, 24.0...120.0, (5, 1, 1), FrameRateRange(minimum: 24, maximum: 120, preferred: 24)),
        (
            FrameRate(24_000, 1001),
            1.0,
            24.0...120.0,
            (5, 1, 1.001),
            FrameRateRange(minimum: 24, maximum: 120, preferred: 24)
        ),
        (
            FrameRate(120_000, 1001),
            1.0,
            24.0...120.0,
            (1, 1, 1.001),
            FrameRateRange(minimum: 120, maximum: 120, preferred: 120)
        ),
        (
            FrameRate(24_000, 1001),
            1.0,
            48.0...60.0,
            (5, 2, 1.001),
            FrameRateRange(minimum: 48, maximum: 60, preferred: 60)
        ),
        (FrameRate(30), 1.0, 60.0...60.0, (2, 1, 1), FrameRateRange(minimum: 30, maximum: 60, preferred: 30)),
        (FrameRate(60), 1.0, 60.0...60.0, (1, 1, 1), FrameRateRange(minimum: 60, maximum: 60, preferred: 60)),
        (FrameRate(24), 1.25, 24.0...120.0, (4, 1, 1), FrameRateRange(minimum: 30, maximum: 120, preferred: 30)),
    ] as [(FrameRate, Double, ClosedRange<Double>, (refreshes: Int, frames: Int, speed: Double), FrameRateRange)])
    func cadence(
        frameRate: FrameRate, rate: Double, display: ClosedRange<Double>, expected: (refreshes: Int, frames: Int, speed: Double), range: FrameRateRange
    ) throws {
        let plan = FramePacing.plan(frameRate: frameRate, rate: rate, refreshRates: display, sync: .displayResample)
        let cadence = try #require(plan.cadence)
        #expect(cadence.refreshes == expected.refreshes && cadence.frames == expected.frames)
        #expect(abs(cadence.speed - expected.speed) < 1e-9)
        #expect(cadence.refreshRate == display.upperBound && cadence.frameRate == frameRate && cadence.rate == rate)
        #expect(plan.range == range)
    }

    /// No cadence within 1%: 25p on 60 Hz (2.4), 71.93p on 120 Hz (1.67), faster than the display, an unknown rate, or
    /// `audio`; the range is `audio`'s.
    @Test(arguments: [
        (FrameRate(25), VideoSync.displayResample, 60.0...60.0, 60.0, 60.0),
        (FrameRate(72_000, 1001), VideoSync.displayResample, 24.0...120.0, 24.0, 120.0),
        (FrameRate(144), VideoSync.displayResample, 24.0...120.0, 24.0, 120.0),
        (nil, VideoSync.displayResample, 48.0...120.0, 48.0, 120.0),
        (FrameRate(24), VideoSync.audio, 24.0...120.0, 24.0, 24.0),
    ] as [(FrameRate?, VideoSync, ClosedRange<Double>, Double, Double)])
    func noCadence(frameRate: FrameRate?, sync: VideoSync, display: ClosedRange<Double>, minimum: Double, preferred: Double) {
        let plan = FramePacing.plan(frameRate: frameRate, rate: 1, refreshRates: display, sync: sync)
        #expect(plan.cadence == nil)
        #expect(plan.range == FrameRateRange(minimum: minimum, maximum: display.upperBound, preferred: preferred))
    }

    /// `audio`: a whole multiple runs at the played rate (one wakeup per frame); otherwise the display's full range. At
    /// rate 1, the content rate as before `playback.rate` counted.
    @Test(arguments: [
        (FrameRate(24), 1.0, 24.0...120.0, 24.0, 24.0),
        (FrameRate(24_000, 1001), 1.0, 24.0...120.0, 24_000.0 / 1001, 24_000.0 / 1001),
        (FrameRate(60), 1.0, 24.0...120.0, 60.0, 60.0),
        (FrameRate(30), 1.0, 60.0...60.0, 30.0, 30.0),
        (FrameRate(24), 1.0, 60.0...60.0, 60.0, 60.0),
        (FrameRate(25), 1.0, 60.0...60.0, 60.0, 60.0),
        (FrameRate(240), 1.0, 24.0...120.0, 24.0, 120.0),
        (FrameRate(24), 1.25, 24.0...120.0, 30.0, 30.0),
        (FrameRate(30), 2.0, 24.0...120.0, 60.0, 60.0),
        (FrameRate(30), 1.5, 24.0...120.0, 24.0, 120.0),
    ] as [(FrameRate, Double, ClosedRange<Double>, Double, Double)])
    func audioRange(frameRate: FrameRate, rate: Double, display: ClosedRange<Double>, minimum: Double, preferred: Double) {
        let plan = FramePacing.plan(frameRate: frameRate, rate: rate, refreshRates: display, sync: .audio)
        #expect(plan.cadence == nil)
        #expect(plan.range == FrameRateRange(minimum: minimum, maximum: display.upperBound, preferred: preferred))
    }

    /// Soft telecine paces on its field grid (`StreamSpec.pacingRate`, 59.94 Hz), so its 3:2 frames fall on refreshes:
    /// 60 Hz in every mode, also on a 120 Hz display; 29.97 fps would run a 30 Hz link and show them 2:1:1:1.
    @Test(arguments: [
        (VideoSync.displayResample, 24.0...120.0, 60.0),
        (VideoSync.displayResample, 48.0...60.0, 60.0),
        (VideoSync.audio, 24.0...120.0, 60_000.0 / 1001),
        (VideoSync.audio, 60.0...60.0, 60_000.0 / 1001),
    ])
    func softTelecinePacesOnTheFieldGrid(sync: VideoSync, display: ClosedRange<Double>, preferred: Double) {
        let spec = StreamSpec(
            size: PixelSize(width: 720, height: 480), pixelFormat: .nv12, color: .bt709, geometry: .identity,
            frameRate: FrameRate(24_000, 1001), timeGrid: FrameRate(60_000, 1001)
        )
        let plan = FramePacing.plan(frameRate: spec.pacingRate, rate: 1, refreshRates: display, sync: sync)
        #expect(plan.range.preferred == preferred)
    }

    @Test func unknownRateUsesTheFullRange() {
        let plan = FramePacing.plan(frameRate: nil, rate: 1, refreshRates: 48...120, sync: .audio)
        #expect(plan.range == FrameRateRange(minimum: 48, maximum: 120, preferred: 120))
    }
}

struct PresentationLatencyEstimatorTests {
    @Test func averagesClampedSamples() {
        let estimator = PresentationLatencyEstimator()
        let expected = HostTime(nanoseconds: 1_000_000_000)
        for _ in 0..<64 {
            estimator.record(expected: expected, presented: expected.advanced(by: 8_000_000))
        }
        #expect(abs(estimator.value - 8_000_000) < 100_000)
        // Early reports count as 0; one outlier moves the estimate by at most 1/8 of the clamp.
        #expect(estimator.record(expected: expected, presented: expected.advanced(by: -1_000_000)) == 0)
        let before = estimator.value
        #expect(estimator.record(expected: expected, presented: expected.advanced(by: 1_000_000_000)) == 50_000_000)
        #expect(estimator.value - before <= 50_000_000 / 8)
    }

    /// Statistics read the estimate; frame selection does not depend on them.
    @Test func statisticsReadTheEstimate() {
        let estimator = PresentationLatencyEstimator()
        let statistics = PlaybackStatistics(presentationLatency: estimator)
        let expected = HostTime(nanoseconds: 1_000_000_000)
        estimator.record(expected: expected, presented: expected.advanced(by: 16_000_000))
        #expect(statistics.snapshot().presentationLatency == estimator.value)
        #expect(PlaybackStatistics().snapshot().presentationLatency == 0)
    }
}

struct PresenterBridgeTests {
    /// A steady latency, e.g. a GPU-heavy plan always a refresh behind, is not late once the estimate follows it; a frame
    /// later than the others is.
    @Test func countsLateAgainstTheSteadyLatency() {
        let statistics = PlaybackStatistics()
        let bridge = PresenterBridge(statistics: statistics, latency: PresentationLatencyEstimator(), onTargetChange: {})
        let refresh: Int64 = 8_333_333
        var index: UInt64 = 0
        func present(late: Int64) {
            index += 1
            let expected = HostTime(nanoseconds: index * UInt64(refresh))
            bridge.frameDidPresent(PresentedFrame(
                pts: MediaTime(value: Int64(index), timescale: 72), generation: 1, expectedTime: expected,
                presentedTime: expected.advanced(by: late)
            ))
        }
        bridge.vsync(VSyncTiming(targetTime: HostTime(nanoseconds: 0), presentationTime: HostTime(nanoseconds: 0), interval: refresh))
        for _ in 0..<64 { present(late: refresh) }
        let settled = statistics.snapshot().framesLate
        #expect(settled > 0 && settled < 8, "Only while the estimate follows the new latency")
        for _ in 0..<64 { present(late: refresh) }
        #expect(statistics.snapshot().framesLate == settled)
        present(late: 2 * refresh)
        #expect(statistics.snapshot().framesLate == settled + 1)
    }
}

struct PCMBufferTests {
    let format = PCMFormat(sampleRate: 1000, channelCount: 2)

    func samples(_ frames: Int, value: Float) -> [Float] { Array(repeating: value, count: frames * 2) }

    @Test func mapsReadPositionToMediaTime() {
        let pcm = PCMBuffer(format: format, capacityFrames: 64, lowWaterFrames: 0, producerWakeup: Wakeup())
        samples(10, value: 1).withUnsafeBufferPointer { _ = pcm.write($0, media: 1_000_000_000, generation: 1) }
        samples(10, value: 2).withUnsafeBufferPointer { _ = pcm.write($0, media: nil, generation: 1) }
        var out = [Float](repeating: 0, count: 8)
        let segment = pcm.segment()
        #expect(segment?.media == 1_000_000_000)
        #expect(segment?.frames == 20)
        out.withUnsafeMutableBufferPointer { pcm.read(into: $0.baseAddress!, frames: 4) }
        // 4 frames at 1 kHz later.
        #expect(pcm.segment()?.media == 1_004_000_000)
    }

    @Test func timestampGapAndGenerationStartNewRuns() {
        let pcm = PCMBuffer(format: format, capacityFrames: 64, lowWaterFrames: 0, producerWakeup: Wakeup())
        samples(10, value: 1).withUnsafeBufferPointer { _ = pcm.write($0, media: 0, generation: 1) }
        samples(5, value: 1).withUnsafeBufferPointer { _ = pcm.write($0, media: 50_000_000, generation: 1) }
        samples(5, value: 2).withUnsafeBufferPointer { _ = pcm.write($0, media: 7_000_000_000, generation: 2) }
        #expect(pcm.writeEnd(generation: 2))

        #expect(pcm.segment()?.frames == 10)
        pcm.skip(frames: 10)
        let gap = pcm.segment()
        #expect(gap?.media == 50_000_000)
        #expect(gap?.frames == 5)
        pcm.skip(frames: 5)
        let next = pcm.segment()
        #expect(next?.generation == 2)
        #expect(next?.media == 7_000_000_000)
        pcm.skip(frames: 5)
        #expect(pcm.segment()?.isEnd == true)
    }
}

struct ComponentSelectorTests {
    struct Decoder: VideoDecoderFactory {
        let id: String
        let level: DecoderSupport
        /// Declines without it in `accepting`.
        var layout = VideoPixelFormat.nv12
        func support(for format: VideoFormat, accepting: Set<VideoPixelFormat>) -> DecoderSupport {
            accepting.contains(layout) ? level : .none(reason: "no accepted layout for \(layout)")
        }
        func make(_ format: VideoFormat, accepting: Set<VideoPixelFormat>, heldFrames: Int, sink: any FrameSink) throws -> any VideoDecoder {
            throw CocoaError(.featureUnsupported)
        }
    }

    static let format = VideoFormat(codec: .h264, chromaFormat: .yuv420, chromaBitDepth: 8, size: PixelSize(width: 2, height: 2))

    @Test func hardwareFirstThenRegistrationOrder() {
        let factories: [any VideoDecoderFactory] = [
            Decoder(id: "sw1", level: .software),
            Decoder(id: "none", level: .none(reason: "4:0:0 is not supported")),
            Decoder(id: "hw1", level: .hardware),
            Decoder(id: "sw2", level: .software),
            Decoder(id: "hw2", level: .hardware),
        ]
        let ordered = ComponentSelector.videoDecoders(factories, for: Self.format, accepting: [.nv12])
        #expect(ordered.factories.map(\.id) == ["hw1", "hw2", "sw1", "sw2"])
        #expect(ordered.declined == ["none: 4:0:0 is not supported"])
    }

    /// docs/architecture/engine.md#decoding: a decoder without an accepted layout declines in `support`.
    @Test func declinesDecodersWithoutAnAcceptedLayout() {
        let factories: [any VideoDecoderFactory] = [
            Decoder(id: "hw", level: .hardware, layout: .p010),
            Decoder(id: "sw", level: .software),
        ]
        let ordered = ComponentSelector.videoDecoders(factories, for: Self.format, accepting: [.nv12, .gray])
        #expect(ordered.factories.map(\.id) == ["sw"])
        #expect(ordered.declined == ["hw: no accepted layout for p010"])
    }

    @Test func reportsEveryFailureThenTheDeclined() {
        var selector = ComponentSelector(.videoDecoder)
        #expect(throws: EngineError.allCandidatesFailed(kind: .videoDecoder, reasons: ["a: x", "b: x", "c: no"])) {
            try selector.select(Candidates(["a", "b"], declined: ["c: no"]), id: { $0 }) { _ -> Int in throw Reason() }
        }
        #expect(selector.chosen == nil)
    }

    /// docs/architecture/engine.md#decoding: a fallback skips what failed before and lists why, in order.
    @Test func fallbackSkipsAndListsEveryFailure() throws {
        var selector = ComponentSelector(.audioDecoder)
        let candidates = Candidates(["a", "b", "c"])
        let made = try selector.select(candidates, id: { $0 }) { name -> String in
            if name == "a" { throw Reason() }
            return name
        }
        #expect(made == "b" && selector.chosen == "b")

        selector.fail("corrupt")
        #expect(try selector.select(candidates, id: { $0 }) { $0 } == "c")
        selector.fail("corrupt")
        #expect(throws: EngineError.allCandidatesFailed(kind: .audioDecoder, reasons: ["a: x", "b: corrupt", "c: corrupt"])) {
            try selector.select(candidates, id: { $0 }) { $0 }
        }
    }

    /// The chosen candidate is tried again (e.g. for a new output format) until it fails.
    @Test func selectingAgainKeepsTheChosenFirst() throws {
        var selector = ComponentSelector(.audioDecoder)
        let candidates = Candidates(["a", "b"])
        _ = try selector.select(candidates, id: { $0 }) { $0 }
        #expect(try selector.select(candidates, id: { $0 }) { $0 } == "a")
    }

    @Test(arguments: [
        (ComponentKind.mediaSource, PlayerError.Code.cannotOpen),
        (.demuxer, .unsupportedFormat),
        (.videoDecoder, .decodeFailed),
        (.audioDecoder, .decodeFailed),
        (.subtitleDecoder, .decodeFailed),
        (.subtitleRenderer, .decodeFailed),
        (.audioOutput, .noPlayableTrack),
        (.presenter, .displayFailed),
        (.displayRuntime, .displayFailed),
        (.imageRenderer, .displayFailed),
    ])
    func everyKindHasAnErrorCode(kind: ComponentKind, code: PlayerError.Code) {
        let error = PlayerError(EngineError.allCandidatesFailed(kind: kind, reasons: ["a: x"]))
        #expect(error == PlayerError(code, detail: "\(kind): a: x"))
    }

    struct Reason: Error, CustomStringConvertible {
        var description: String { "x" }
    }

    /// docs/architecture/engine.md#interruption: a demuxer's `cancel()` interrupts the connect of a URL it opens (an HLS segment)
    /// through the opener, and every later open fails.
    @Test func openerCancelInterruptsAConnect() async throws {
        let stalling = StallingSource(stall: .connect)
        let opener = SchemeMediaOpener(factories: [StallingSourceFactory(source: stalling)])
        let opening = Task.detached { try opener.open(URL(filePath: "/segment.ts")) }
        while !stalling.isBlocked.load(ordering: .acquiring) { try await Task.sleep(for: .milliseconds(1)) }
        opener.cancel()
        await #expect(throws: CancellationError.self) { try await opening.value }
        #expect(stalling.isCancelled)
        #expect(throws: CancellationError.self) { try opener.open(URL(filePath: "/next.ts")) }
    }

    /// A source the opener returned, still alive, is cancelled with it: a segment read while the demuxer is made.
    @Test func openerCancelStopsTheSourcesItOpened() throws {
        let reading = StallingSource(stall: .read)
        let opener = SchemeMediaOpener(factories: [StallingSourceFactory(source: reading)])
        let source = try opener.open(URL(filePath: "/segment.ts"))
        opener.cancel()
        #expect(reading.isCancelled)
        _ = source
    }
}

@Suite(.timeLimit(.minutes(1)))
struct DataThreadTests {
    /// A decoder fallback and an unload may both wait for the Video decode thread.
    @Test func everyJoinReturns() async {
        let gate = DispatchSemaphore(value: 0)
        let thread = DataThread(name: "Flow.Test", qualityOfService: .utility) { gate.wait() }
        thread.start()
        async let first: Void = thread.join()
        async let second: Void = thread.join()
        // Both joins are waiting before the thread finishes.
        try? await Task.sleep(for: .milliseconds(20))
        gate.signal()
        _ = await (first, second)
        // And one after it finished.
        await thread.join()
    }
}
