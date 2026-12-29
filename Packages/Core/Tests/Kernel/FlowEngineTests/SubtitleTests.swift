@_spi(Testing) @_spi(Benchmark) @testable import FlowEngine
import CoreVideo
import FlowController
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import Synchronization
import Testing

/// docs/architecture/subtitles.md with mock decoder and renderer: selection, the Subtitle thread, the overlay queue, seek,
/// and switching tracks.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct SubtitleTests {
    typealias Cue = MockSubtitleTrack.Cue

    static let first = MockSubtitleTrack(cues: [
        Cue(start: 0.2, duration: 0.3, text: "A"),
        Cue(start: 0.8, duration: 0.4, text: "B"),
        Cue(start: 1.4, duration: 0.3, text: "C"),
    ])
    static let second = MockSubtitleTrack(isDefault: false, cues: [
        Cue(start: 0, duration: 2, text: "X"),
    ])

    func overlayText(_ entry: RenderLog.Entry, _ harness: Harness) -> String? {
        harness.subtitleRenderers[0].log.text(of: entry.overlay)
    }

    // Thread counts are awaited: a thread's id appears only once it runs, which a loaded machine may delay.
    @Test func noSubtitleTrackAddsNoThread() async throws {
        let harness = Harness(media: MockMedia(duration: 1))
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.session.engineThreadIDs.count == 4 }, "Demux, Video decode, Audio decode, Render")
        #expect(harness.player.value(of: .subTrack) == nil)
        #expect(harness.subtitleRenderers[0].log.live.load(ordering: .relaxed) == 0)
        #expect(harness.runtime.plans.withLock { !$0.isEmpty && !$0.contains(where: Self.blendsOverlays) })
        await harness.session.shutdown()
    }

    nonisolated static func blendsOverlays(_ plan: DisplayPlan?) -> Bool {
        plan?.passes.last?.overlay != nil
    }

    /// Attached overlays add the `overlay` step; turning subtitles off compiles the Minimal plan again.
    @Test func overlayStepFollowsTheTrack() async throws {
        let harness = Harness(media: MockMedia(duration: 2, subtitles: [Self.first]))
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.session.state == .ready })
        let plans = harness.runtime.plans.withLock { $0 }
        #expect(plans.count == 1 && Self.blendsOverlays(plans.last), "The default track's overlays are in the first plan (PERF-02)")
        try harness.player.set(.subTrack, to: nil)
        #expect(await harness.wait { harness.events.contains(.trackSwitched) })
        #expect(await harness.wait { harness.runtime.plans.withLock { !Self.blendsOverlays($0.last) } })
        await harness.session.shutdown()
    }

    /// A default track's overlay plan the runtime has not prepared: the load awaits its preparation, and the first
    /// pipeline has the overlays (PERF-02).
    @Test func loadAwaitsPreparationOfTheOverlayPlan() async throws {
        let gate = MockAsyncGate()
        let runtime = MockDisplayRuntime(requiresPreparation: { Self.blendsOverlays($0) }, preparationGate: gate)
        let harness = Harness(media: MockMedia(duration: 2, subtitles: [Self.first]), runtime: runtime)
        // The load returns once the display is bound, so only after the preparation.
        let loading = Task { try await harness.start(paused: true) }
        #expect(await harness.wait { runtime.preparations.withLock { $0.count } == 1 })
        #expect(runtime.plans.withLock { $0.isEmpty })
        #expect(harness.session.state != .ready)

        gate.open()
        try await loading.value
        #expect(await harness.wait { harness.session.state == .ready })
        let plans = runtime.plans.withLock { $0 }
        #expect(plans.count == 1 && Self.blendsOverlays(plans.first))
        #expect(runtime.preparations.withLock { $0.count } == 1)
        await harness.session.shutdown()
    }

    /// Whether plans need preparation; the test turns it off for the load that replaces the waiting one.
    final class PreparationSwitch: Sendable {
        let isOn = Atomic<Bool>(true)
    }

    /// A load waiting for its overlay plan's preparation is replaced (by another load or a stop): once prepared, it
    /// applies nothing, builds no pipeline, and leaves the presenter's vsync to whatever replaced it.
    @Test(arguments: [false, true])
    func replacedLoadWaitingForPreparationLeavesTheDisplay(byStop: Bool) async throws {
        let gate = MockAsyncGate()
        let needed = PreparationSwitch()
        let runtime = MockDisplayRuntime(requiresPreparation: { _ in needed.isOn.load(ordering: .relaxed) }, preparationGate: gate)
        let harness = Harness(media: MockMedia(duration: 3, subtitles: [Self.first]), runtime: runtime)
        let waiting = Task { try await harness.start() }
        #expect(await harness.wait { runtime.preparations.withLock { $0.count } == 1 })
        needed.isOn.store(false, ordering: .relaxed)
        if byStop {
            try await harness.player.execute(.stop)
        } else {
            try await harness.player.execute(.load, LoadRequest(#require(URL(string: "mock://clip"))))
            #expect(await harness.wait { harness.session.state == .playing })
        }
        let presenter = try #require(harness.presenters.last)
        let plans = runtime.plans.withLock { $0.count }
        let applied = presenter.appliedOutputs.withLock { $0.count }
        #expect(plans == (byStop ? 0 : 1))

        gate.open()
        _ = try? await waiting.value
        #expect(await harness.wait { runtime.prepared.withLock { $0.count } == 1 })
        if byStop {
            try await Task.sleep(for: .milliseconds(50))
            #expect(harness.renders == 0)
        } else {
            let renders = harness.renders
            #expect(await harness.wait { harness.renders > renders + 3 }, "The replacing load keeps the vsync")
        }
        #expect(runtime.plans.withLock { $0.count } == plans)
        #expect(presenter.appliedOutputs.withLock { $0.count } == applied)
        await harness.session.shutdown()
    }

    /// Turning subtitles on with an overlay plan the runtime has not prepared: the current pipeline keeps drawing while
    /// the runtime prepares it off the main actor, then the overlay plan is applied once
    /// (docs/architecture/rendering.md#compilation).
    @Test func overlayPlanAppliesOnceAfterPreparation() async throws {
        let gate = MockAsyncGate()
        let runtime = MockDisplayRuntime(requiresPreparation: { Self.blendsOverlays($0) }, preparationGate: gate)
        let harness = Harness(media: MockMedia(duration: 3, subtitles: [Self.second]), runtime: runtime)
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .playing })
        let presenter = try #require(harness.presenters.last)
        let plan = harness.session.displayPlan
        let applied = presenter.appliedOutputs.withLock { $0.count }

        try harness.player.set(.subTrack, to: 1)
        #expect(await harness.wait { runtime.preparations.withLock { $0.count } == 1 })
        let renders = harness.renders
        #expect(await harness.wait { harness.renders > renders + 2 }, "The current pipeline keeps drawing")
        #expect(harness.session.displayPlan == plan)
        #expect(presenter.appliedOutputs.withLock { $0.count } == applied)
        #expect(!runtime.plans.withLock { $0.contains(where: Self.blendsOverlays) })

        gate.open()
        #expect(await harness.wait { Self.blendsOverlays(harness.session.displayPlan) })
        #expect(runtime.plans.withLock { $0.count(where: Self.blendsOverlays) } == 1)
        #expect(presenter.appliedOutputs.withLock { $0.count } == applied + 1)
        #expect(runtime.preparations.withLock { $0.count } == 1)
        await harness.session.shutdown()
    }

    /// A runtime that rejects the overlay plan keeps the plan without overlays, and later changes still recompile.
    @Test func rejectedOverlayPlanKeepsRecompiling() async throws {
        let harness = Harness(media: MockMedia(duration: 2, subtitles: [Self.first]), runtime: MockDisplayRuntime(rejectsOverlays: true))
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.session.state == .ready })
        #expect(!Self.blendsOverlays(harness.session.displayPlan))
        try harness.player.set(.videoRotate, to: 90)
        #expect(harness.session.displayPlan?.geometry.rotation == .clockwise90)
        await harness.session.shutdown()
    }

    /// Without a default track, or without a renderer for the decoder's kind, subtitles stay off at no cost.
    @Test(arguments: [true, false])
    func offWithoutDefaultTrackOrRenderer(hasRenderer: Bool) async throws {
        let track = MockSubtitleTrack(isDefault: !hasRenderer, cues: Self.first.cues)
        let harness = Harness(
            media: MockMedia(duration: 1, subtitles: [track]),
            subtitleRenderers: hasRenderer ? [MockSubtitleRendererFactory()] : []
        )
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.session.engineThreadIDs.count == 4 })
        #expect(harness.player.value(of: .subTrack) == nil)
        #expect(harness.subtitleDecoders[0].counters.live.load(ordering: .relaxed) == 0)
        await harness.session.shutdown()
    }

    /// docs/architecture/rendering.md#runtime-interface: a runtime without the `overlay` step draws no subtitles, so they
    /// are off as without a renderer, and choosing the track finds none.
    @Test func runtimeWithoutOverlayLeavesSubtitlesOff() async throws {
        let runtime = MockDisplayRuntime(supportedSteps: Set(DisplayStep.Kind.allCases).subtracting([.overlay]))
        let harness = Harness(media: MockMedia(duration: 2, subtitles: [Self.first]), runtime: runtime)
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.session.state == .ready && harness.renders > 0 })
        #expect(harness.player.value(of: .subTrack) == nil)
        #expect(harness.session.activeComponents.subtitleRenderer == nil)
        #expect(harness.subtitleRenderers[0].log.live.load(ordering: .relaxed) == 0)

        try harness.player.set(.subTrack, to: 1)
        #expect(await harness.wait { harness.events.contains(.trackSwitched) })
        #expect(harness.player.value(of: .subTrack) == nil)
        #expect(harness.runtime.plans.withLock { !$0.contains(where: Self.blendsOverlays) })
        await harness.session.shutdown()
    }

    /// `EngineConfiguration.subtitleLanguages` picks the track over the default flag.
    @Test func preferredLanguagePicksTheTrack() async throws {
        let german = MockSubtitleTrack(isDefault: false, language: "ger", cues: Self.second.cues)
        let harness = Harness(media: MockMedia(duration: 1, subtitles: [Self.first, german])) {
            $0.subtitleLanguages = ["de-DE"]
        }
        try await harness.start(paused: true)
        #expect(harness.player.value(of: .subTrack) == 2)
        await harness.session.shutdown()
    }

    @Test func defaultTrackShowsOverlaysByDisplayTime() async throws {
        let harness = Harness(media: MockMedia(duration: 2, subtitles: [Self.first]), hostClock: ManualHostClock())
        try await harness.start()
        #expect(harness.player.value(of: .subTrack) == 1)
        #expect(await harness.wait { harness.session.engineThreadIDs.count == 5 }, "plus Flow.Subtitle")
        #expect(await harness.playAudio(frames: true) { harness.session.state == .ended })

        #expect(harness.subtitleRenderers[0].log.added.withLock { $0 } == ["A", "B", "C"])
        let entries = harness.runtime.renders.snapshot
        let texts = entries.map { overlayText($0, harness) }
        #expect(Set(texts.compactMap(\.self)) == ["A", "B", "C"])
        // The overlay follows the display time, a frame or so after the frame's PTS at most.
        let frame = 1.0 / 30 + 0.02
        for (entry, text) in zip(entries, texts) {
            let pts = entry.pts.seconds
            let cue = Self.first.cues.first { $0.text == text }
            if let cue {
                #expect(pts >= cue.start - frame && pts < cue.start + cue.duration + 0.001, "\(text ?? "") at \(pts)")
            } else {
                #expect(!Self.first.cues.contains { pts >= $0.start + frame && pts < $0.start + $0.duration - frame }, "none at \(pts)")
            }
        }
        await harness.session.shutdown()
        #expect(harness.subtitleRenderers[0].log.live.load(ordering: .relaxed) == 0)
        #expect(harness.subtitleDecoders[0].counters.live.load(ordering: .relaxed) == 0)
    }

    /// docs/architecture/subtitles.md#adjustments: `sub.delay` set before loading shows each cue that much later.
    @Test func delayShiftsOverlaysByDisplayTime() async throws {
        let harness = Harness(media: MockMedia(duration: 2, subtitles: [Self.first]), hostClock: ManualHostClock())
        let delay = 0.3
        try harness.player.set(.subDelay, to: delay)
        try await harness.start()
        #expect(await harness.playAudio(frames: true) { harness.session.state == .ended })

        let entries = harness.runtime.renders.snapshot
        let texts = entries.map { overlayText($0, harness) }
        #expect(Set(texts.compactMap(\.self)) == ["A", "B", "C"])
        let frame = 1.0 / 30 + 0.02
        for (entry, text) in zip(entries, texts) {
            let pts = entry.pts.seconds - delay
            if let cue = Self.first.cues.first(where: { $0.text == text }) {
                #expect(pts >= cue.start - frame && pts < cue.start + cue.duration + 0.001, "\(text ?? "") at \(entry.pts.seconds)")
            } else {
                #expect(!Self.first.cues.contains { pts >= $0.start + frame && pts < $0.start + $0.duration - frame }, "none at \(pts)")
            }
        }
        await harness.session.shutdown()
    }

    /// Paused, changing `sub.delay` or the style draws again at once; a cue that ended shows again when the delay moves
    /// back to it.
    @Test func pausedAdjustmentDrawsAgain() async throws {
        let harness = Harness(media: MockMedia(duration: 2, subtitles: [Self.first]))
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.session.state == .ready })
        #expect(await harness.wait { harness.subtitleRenderers[0].log.added.withLock { $0.count } == 3 })
        func showing() -> String? {
            harness.runtime.renders.snapshot.last.flatMap { overlayText($0, harness) }
        }

        try harness.player.set(.subDelay, to: -0.3)
        #expect(await harness.wait { showing() == "A" })
        try harness.player.set(.subDelay, to: -0.9)
        #expect(await harness.wait { showing() == "B" })
        try harness.player.set(.subDelay, to: -0.3)
        #expect(await harness.wait { showing() == "A" }, "A ended in subtitle time but is kept")

        let style = SubtitleStyle(scale: 1.5, position: 80)
        try harness.player.set(.subScale, to: style.scale)
        try harness.player.set(.subPos, to: style.position)
        #expect(await harness.wait { harness.subtitleRenderers[0].log.style.withLock { $0 } == style })
        #expect(await harness.wait { showing() == "A" })

        try harness.player.set(.subDelay, to: 0)
        #expect(await harness.wait { harness.runtime.renders.snapshot.last?.overlay == nil })
        #expect(harness.runtime.renders.snapshot.allSatisfy { $0.pts == .zero }, "No seek")
        await harness.session.shutdown()
    }

    /// Paused, a seek renders the cue at the target although vsync stopped after the first frame (`RunLoopWakeup`).
    @Test func pausedSeekDrawsTheCueAtTheTarget() async throws {
        let harness = Harness(media: MockMedia(duration: 2, subtitles: [Self.first]))
        try await harness.start(paused: true)
        let session = harness.session
        #expect(await harness.wait { session.state == .ready })
        // Ready does not wait for subtitles: a cue of the load added later would pass for the first after the seek.
        let added = Self.first.cues.count
        #expect(await harness.wait { harness.subtitleRenderers[0].log.added.withLock { $0.count } == added })
        let flushes = harness.subtitleRenderers[0].log.flushes.load(ordering: .relaxed)

        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 1), mode: .exact))
        #expect(await harness.wait {
            harness.runtime.renders.snapshot.last.map { overlayText($0, harness) == "B" && $0.pts == MediaTime(seconds: 1) } == true
        })
        #expect(harness.subtitleRenderers[0].log.flushes.load(ordering: .relaxed) > flushes)
        // The demuxer sends cue B again after the seek: it covers the target.
        #expect(harness.subtitleRenderers[0].log.added.withLock { $0.dropFirst(added).first } == "B")
        await session.shutdown()
    }

    /// docs/architecture/subtitles.md#subtitle-thread: a frame step's clock starts at the frame it lands on, not at its
    /// target (the frame on screen), so the overlay is the one at that frame: none just before cue B, B on its frame.
    @Test func frameStepsDrawTheCueAtTheFrame() async throws {
        let harness = Harness(media: MockMedia(duration: 2, subtitles: [Self.first]))
        try await harness.start(paused: true)
        let session = harness.session
        #expect(await harness.wait { session.state == .ready })
        func shows(_ index: Int64, _ text: String?) -> Bool {
            session.state == .ready && harness.runtime.renders.snapshot.last.map {
                $0.pts == MediaTime(value: index, timescale: 30) && overlayText($0, harness) == text
            } == true
        }

        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 0.8)))
        try #require(await harness.wait { shows(24, "B") })
        try await harness.player.execute(.frameStep, .backward)
        #expect(await harness.wait { shows(23, nil) }, "B starts at the target, after the frame")
        try await harness.player.execute(.frameStep, .forward)
        #expect(await harness.wait { shows(24, "B") })
        await session.shutdown()
    }

    /// docs/architecture/subtitles.md#overlay-queue: forward steps take queued frames and hold the clock at each, so the
    /// overlay follows them, also past what was rendered ahead (`overlayLookahead`) when they paused: passing `refillAt`
    /// wakes the Subtitle thread.
    @Test func forwardStepsPastTheLookaheadDrawTheCueAtEachFrame() async throws {
        let harness = Harness(media: MockMedia(duration: 2, subtitles: [Self.first]))
        try await harness.start(paused: true)
        let session = harness.session
        #expect(await harness.wait { session.state == .ready })
        func shows(_ index: Int64, _ text: String?) -> Bool {
            harness.runtime.renders.snapshot.last.map {
                $0.pts == MediaTime(value: index, timescale: 30) && overlayText($0, harness) == text
            } == true
        }

        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 0.4)))
        // Steps during the seek would only pause.
        try #require(await harness.wait { shows(12, "A") && session.state == .ready })
        let seeks = harness.events.count { if case .seek = $0 { true } else { false } }
        // A until 0.5 s (frame 15), B from 0.8 s (24) to 1.2 s (36), C from 1.4 s (42).
        for index in Int64(13)...43 {
            let text: String? = switch index {
            case ..<15: "A"
            case 24..<36: "B"
            case 42...: "C"
            default: nil
            }
            try await harness.player.execute(.frameStep, .forward)
            try #require(await harness.wait { shows(index, text) }, "Frame \(index)")
        }
        #expect(harness.events.count { if case .seek = $0 { true } else { false } } == seeks)
        await session.shutdown()
    }

    /// Switching tracks re-reads the new track without a new generation, so video goes on without repeating frames.
    /// Long enough that a loaded machine draws the new track before the end.
    @Test func switchingTracksKeepsThePlayback() async throws {
        let harness = Harness(media: MockMedia(duration: 4, subtitles: [
            Self.first,
            MockSubtitleTrack(isDefault: false, cues: [Cue(start: 0, duration: 4, text: "X")]),
        ]))
        try await harness.start()
        let session = harness.session
        #expect(await harness.wait { session.state == .playing && harness.position > 0.4 })
        let generation = harness.runtime.renders.lastGeneration.load(ordering: .relaxed)

        try harness.player.set(.subTrack, to: 2)
        #expect(await harness.wait { harness.events.contains(.trackSwitched) })
        #expect(harness.player.value(of: .subTrack) == 2)
        #expect(await harness.wait { harness.runtime.renders.snapshot.last.map { overlayText($0, harness) } == "X" }, harness.waitContext)

        try harness.player.set(.subTrack, to: nil)
        #expect(await harness.wait { harness.events.count { $0 == .trackSwitched } == 2 })
        #expect(await harness.wait { harness.runtime.renders.snapshot.last?.overlay == nil })
        #expect(await harness.wait { session.engineThreadIDs.count == 4 })

        #expect(await harness.wait(timeout: 10) { session.state == .ended })
        let entries = harness.runtime.renders.snapshot
        #expect(entries.allSatisfy { $0.generation == generation }, "No seek")
        let times = entries.map(\.pts)
        #expect(zip(times, times.dropFirst()).allSatisfy { $0 <= $1 }, "No frame repeats after the re-read")
        #expect(harness.subtitleRenderers[0].log.live.load(ordering: .relaxed) == 0)
        await session.shutdown()
    }

    /// While the new track's decoder is being made, the old track's ring is no longer fed: a full ring nobody reads would
    /// stop the Demux thread and starve video and audio.
    @Test func slowSwitchKeepsDemuxing() async throws {
        let dense = MockSubtitleTrack(cues: (0..<60).map { Cue(start: Double($0) * 0.05, duration: 0.05, text: "\($0)") })
        let decoders = MockSubtitleDecoderFactory()
        let harness = Harness(
            media: MockMedia(duration: 3, subtitles: [dense, Self.second]),
            subtitleDecoders: [decoders]
        ) {
            $0.subtitlePacketCapacity = 4
            $0.packetReadahead = 8
            $0.packetLowWater = 4
        }
        try await harness.start()
        let session = harness.session
        #expect(await harness.wait { session.state == .playing && harness.position > 0.3 })

        decoders.gate.close()
        try harness.player.set(.subTrack, to: 2)
        let switched = harness.runtime.renders.lastPTS.load(ordering: .relaxed)
        #expect(await harness.wait { harness.runtime.renders.lastPTS.load(ordering: .relaxed) > switched + 1_000_000_000 })
        decoders.gate.open()
        #expect(await harness.wait { harness.events.contains(.trackSwitched) })
        #expect(harness.player.value(of: .subTrack) == 2)
        await session.shutdown()
    }

    /// Changing `sub.track` back to the track playing while a switch is queued, or to `nil` while one is making its decoder
    /// (`sub.track`'s track is off meanwhile), still counts: the later request wins.
    @Test(arguments: [false, true])
    func changingBackDuringASwitchWins(inProgress: Bool) async throws {
        let decoders = MockSubtitleDecoderFactory()
        let harness = Harness(media: MockMedia(duration: 3, subtitles: [Self.first, Self.second]), subtitleDecoders: [decoders])
        try await harness.start(paused: true)
        let session = harness.session
        #expect(await harness.wait { session.state == .ready && session.engineThreadIDs.count == 5 })

        let last: Int? = inProgress ? nil : 1
        if inProgress { decoders.gate.close() }
        try harness.player.set(.subTrack, to: 2)
        // The old Subtitle thread stopped: the switch waits in the new decoder's `make`.
        if inProgress { #expect(await harness.wait { session.engineThreadIDs.count == 4 }) }
        try harness.player.set(.subTrack, to: last)
        decoders.gate.open()

        if inProgress { #expect(await harness.wait { harness.events.contains(.trackSwitched) }) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(harness.player.value(of: .subTrack) == last)
        #expect(harness.player.value(of: .playbackTracks).filter { $0.kind == .subtitle }.map(\.isSelected) == [last == 1, false])
        #expect(await harness.wait { session.engineThreadIDs.count == (last == nil ? 4 : 5) })
        #expect(await harness.wait { decoders.counters.live.load(ordering: .relaxed) == (last == nil ? 0 : 1) })
        await session.shutdown()
    }

    /// A track number beyond the file's tracks turns subtitles off.
    @Test func unknownTrackTurnsSubtitlesOff() async throws {
        let harness = Harness(media: MockMedia(duration: 2, subtitles: [Self.first]))
        try await harness.start(paused: true)
        #expect(harness.player.value(of: .subTrack) == 1)
        try harness.player.set(.subTrack, to: 3)
        #expect(await harness.wait { harness.events.contains(.trackSwitched) })
        #expect(harness.player.value(of: .subTrack) == nil)
        #expect(await harness.wait { harness.session.engineThreadIDs.count == 4 })
        await harness.session.shutdown()
    }

    /// `playback.tracks` lists every track before `fileLoaded`; its subtitle selection follows switches and clears on stop.
    @Test func trackListFollowsTheSubtitleTrack() async throws {
        let titled = MockSubtitleTrack(isDefault: false, language: "ger", title: "Forced", cues: Self.second.cues)
        let harness = Harness(media: MockMedia(duration: 2, subtitles: [Self.first, titled]))
        var atLoad: [PlayerTrack]?
        let token = harness.player.onEvent { [player = harness.player] event in
            if case .fileLoaded = event { atLoad = player.value(of: .playbackTracks) }
        }
        try await harness.start(paused: true)
        let expected = [
            PlayerTrack(kind: .video, number: 1, codec: .h264, isDefault: true, isSelected: true),
            PlayerTrack(kind: .audio, number: 1, codec: .aac, isSelected: true),
            PlayerTrack(kind: .subtitle, number: 1, codec: .movText, isDefault: true, isSelected: true),
            PlayerTrack(kind: .subtitle, number: 2, codec: .movText, language: "ger", title: "Forced"),
        ]
        #expect(atLoad == expected)

        try harness.player.set(.subTrack, to: 2)
        #expect(await harness.wait { harness.events.contains(.trackSwitched) })
        #expect(harness.player.value(of: .playbackTracks).map(\.isSelected) == [true, true, false, true])
        try harness.player.set(.subTrack, to: nil)
        #expect(await harness.wait { harness.events.count { $0 == .trackSwitched } == 2 })
        #expect(harness.player.value(of: .playbackTracks).map(\.isSelected) == [true, true, false, false])

        try await harness.player.execute(.stop)
        #expect(harness.player.value(of: .playbackTracks).isEmpty)
        _ = token
        await harness.session.shutdown()
    }

    /// The playing track's decoder and renderer are in the statistics' components; none while off.
    @Test func componentsNameTheSubtitleImplementations() async throws {
        let harness = Harness(media: MockMedia(duration: 2, subtitles: [Self.first]))
        try await harness.start(paused: true)
        var components = harness.player.statistics.components
        #expect(components.subtitleDecoder == "mock-subtitle-decoder")
        #expect(components.subtitleRenderer == "mock-subtitle-renderer")
        try harness.player.set(.subTrack, to: nil)
        #expect(await harness.wait { harness.events.contains(.trackSwitched) })
        components = harness.player.statistics.components
        #expect(components.subtitleDecoder == nil)
        #expect(components.subtitleRenderer == nil)
        await harness.session.shutdown()
    }

    /// docs/architecture/engine.md#decoding: a renderer that fails falls back to the next, as decoders do.
    @Test func fallsBackToTheNextRenderer() async throws {
        let harness = Harness(
            media: MockMedia(duration: 2, subtitles: [Self.first]),
            subtitleRenderers: [MockSubtitleRendererFactory(id: "broken", failsToMake: true), MockSubtitleRendererFactory()]
        )
        try await harness.start(paused: true)
        #expect(harness.player.value(of: .subTrack) == 1)
        #expect(harness.player.statistics.components.subtitleRenderer == "mock-subtitle-renderer")
        await harness.session.shutdown()
    }

    @Test func decoderFailureTurnsSubtitlesOff() async throws {
        let harness = Harness(
            media: MockMedia(duration: 1.5, subtitles: [Self.first]),
            subtitleDecoders: [MockSubtitleDecoderFactory(failsAfterPackets: 1)]
        )
        try await harness.start()
        #expect(await harness.wait { harness.player.value(of: .subTrack) == nil })
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(await harness.wait { harness.session.engineThreadIDs.count == 4 })
        await harness.session.shutdown()
    }
}

/// `OverlaySelector` on its own: display-time choice, serials, and wakeups.
struct OverlaySelectorTests {
    func entry(_ start: Int64, _ frame: OverlayFrame?, serial: UInt32) -> OverlayEntry {
        OverlayEntry(start: start, frame: frame, serial: serial)
    }

    func frame() throws -> OverlayFrame {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 4, 4, kCVPixelFormatType_32BGRA, nil, &buffer)
        let target = OverlayTarget(size: PixelSize(width: 4, height: 4), video: PixelRect(x: 0, y: 0, width: 4, height: 4))
        return try OverlayFrame(image: #require(buffer), rect: PixelRect(x: 0, y: 0, width: 4, height: 4), target: target)
    }

    @Test func takesEntriesByStartAndNewSerialsAtOnce() throws {
        let queue = OverlayQueue(capacity: 8)
        let (one, two) = try (frame(), frame())
        var selector = OverlaySelector()
        queue.serial.store(1, ordering: .relaxed)
        #expect(queue.ring.push(entry(100, one, serial: 1)))
        #expect(queue.ring.push(entry(200, nil, serial: 1)))

        // A serial's first entry is taken at once, even before its start.
        var changed = selector.select(from: queue, time: 50)
        #expect(changed)
        #expect(selector.current?.frame?.image === one.image)
        changed = selector.select(from: queue, time: 150)
        #expect(!changed)
        changed = selector.select(from: queue, time: 200)
        #expect(changed, "Cleared")
        #expect(selector.current?.frame == nil)

        // Entries of an older serial are dropped; the current overlay stays until the new serial's first entry.
        #expect(queue.ring.push(entry(300, one, serial: 1)))
        queue.serial.store(2, ordering: .relaxed)
        changed = selector.select(from: queue, time: 400)
        #expect(!changed)
        #expect(queue.ring.isEmpty)
        #expect(queue.ring.push(entry(250, two, serial: 2)))
        changed = selector.select(from: queue, time: 260)
        #expect(changed)
        #expect(selector.current?.frame?.image === two.image)
    }

    @Test func unchangedFrameIsNoChange() throws {
        let queue = OverlayQueue(capacity: 8)
        let one = try frame()
        var selector = OverlaySelector()
        queue.serial.store(1, ordering: .relaxed)
        #expect(queue.ring.push(entry(0, one, serial: 1)))
        #expect(queue.ring.push(entry(10, one, serial: 1)))
        var changed = selector.select(from: queue, time: 0)
        #expect(changed)
        changed = selector.select(from: queue, time: 10)
        #expect(!changed)
    }
}

/// `SubtitleWorker` on a virtual clock, with the test as the Render thread.
struct SubtitleWorkerTests {
    typealias Cue = MockSubtitleTrack.Cue

    /// A cue at 0, then cues every 30 ms from 1 s: more changes than the queue holds within the lookahead.
    static let cues = [Cue(start: 0, duration: 0.1, text: "A")]
        + (0..<20).map { Cue(start: 1 + Double($0) * 0.03, duration: 0.03, text: "\($0)") }
    static let media = MockMedia(duration: 2, hasVideo: false, hasAudio: false, subtitles: [MockSubtitleTrack(cues: cues)])

    /// Stopped by a full queue, the worker waits for the Render thread to take entries, not for the display time: a
    /// stale `refillAt` would wake it on every vsync for nothing.
    @Test func fullQueueWaitsForTheLowWater() async throws {
        let host = ManualHostClock(HostTime(nanoseconds: 0))
        let clock = PlaybackClock(hostClock: host)
        clock.start(at: 0, rate: 1)
        let shared = PlaybackAtomics(statistics: PlaybackStatistics())
        let packets = PacketQueue(trackIndex: 2, capacity: 64, lowWater: 0, consumerWakeup: Wakeup(), producerWakeup: Wakeup())
        // Low water 0: only taking the second of the two entries below wakes the worker. Woken after the first, it may fill
        // the queue before the second is taken, which leaves 7 above the low water and nothing to wake it again.
        let overlays = OverlayQueue(capacity: 8, lowWater: 0, producerWakeup: packets.consumerWakeup)
        let demuxer = MockDemuxer(media: Self.media)
        demuxer.setEnabledTracks([2])
        while var packet = try demuxer.readPacket() {
            packet.generation = shared.currentGeneration.rawValue
            #expect(packets.push(.packet(packet)))
        }
        let worker = try SubtitleWorker(
            packets: packets,
            overlays: overlays,
            decoder: MockSubtitleDecoderFactory().make(SubtitleFormat(codec: .movText)),
            renderer: MockSubtitleRendererFactory().make(assHeader: nil, attachments: []),
            shared: shared,
            clock: clock,
            step: MediaTime(value: 1, timescale: 30),
            lookahead: 0.5,
            adjustment: SubtitleAdjustment(),
            onFailure: { _ in }
        )
        let size = PixelSize(width: 16, height: 16)
        let target = OverlayTarget(size: size, video: PixelRect(x: 0, y: 0, width: 16, height: 16))
        worker.setLayout(SubtitleWorker.Layout(target: target, adjustment: SubtitleAdjustment()))
        let thread = DataThread(name: "Flow.Subtitle", qualityOfService: .userInitiated) { worker.run() }
        thread.start()
        // A then its clear, stopped by the lookahead before the cues at 1 s.
        try await eventually { packets.ring.isEmpty && packets.consumerWakeup.hasWaiter }
        #expect(overlays.ring.count == 2)
        #expect(overlays.refillAt.load(ordering: .relaxed) == 750_000_000)

        // Past `refillAt`, taking both entries: the worker renders from 1 s until the queue is full.
        host.advance(milliseconds: 800)
        var selector = OverlaySelector()
        _ = selector.select(from: overlays, time: 800_000_000)
        try await eventually { overlays.isFull && packets.consumerWakeup.hasWaiter }

        // A vsync with nothing due takes nothing and must not wake the worker.
        #expect(overlays.refillAt.load(ordering: .relaxed) > 800_000_000)
        _ = selector.select(from: overlays, time: 800_000_000)
        #expect(packets.consumerWakeup.hasWaiter)

        worker.halt()
        await thread.join()
    }
}
