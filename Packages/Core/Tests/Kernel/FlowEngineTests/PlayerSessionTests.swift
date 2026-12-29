import FlowComponents
import FlowController
import FlowDiagnostics
@_spi(Testing) import FlowEngine
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import FlowSampling
import FlowTestSupport
import Foundation
import Synchronization
import Testing

/// Core integration tests (docs/architecture.md#testing): full lifecycle with mock modules, real threads, and real time.
@MainActor
final class Harness {
    let store = ComponentStore()
    let player = PlayerController()
    let presenters: MockPresenterFactory
    let runtime: MockDisplayRuntime
    let outputs: MockAudioOutputFactory
    let images: MockImageRuntime
    let videoDecoders: [MockVideoDecoderFactory]
    let audioDecoders: [MockAudioDecoderFactory]
    let subtitleDecoders: [MockSubtitleDecoderFactory]
    let subtitleRenderers: [MockSubtitleRendererFactory]
    let session: PlayerSession
    /// The session's clock when virtual; the monitor then polls and the audio output pulls only as the test advances it.
    let hostClock: ManualHostClock?
    private(set) var events: [PlayerEvent] = []
    private var eventToken: ObserverToken?

    init(
        media: MockMedia = MockMedia(),
        mediaSources: [any MediaSourceFactory] = [MockSourceFactory()],
        demuxer: (any DemuxerFactory)? = nil,
        videoDecoders: [MockVideoDecoderFactory] = [MockVideoDecoderFactory(id: "mock-hw")],
        audioDecoders: [MockAudioDecoderFactory] = [MockAudioDecoderFactory()],
        subtitleDecoders: [MockSubtitleDecoderFactory] = [MockSubtitleDecoderFactory()],
        subtitleRenderers: [MockSubtitleRendererFactory] = [MockSubtitleRendererFactory()],
        withDisplay: Bool = true,
        vsyncInterval: Double = 1.0 / 120,
        frameRateRequestDelay: Double = 0,
        frameRateGate: MockGate? = nil,
        staleAudioHostTime: Bool = false,
        audioOutputFails: Bool = false,
        passthrough: [PCMFormat] = [],
        runtime: MockDisplayRuntime = MockDisplayRuntime(),
        nodes: [any RenderNode] = [],
        frameRuntimes: [any FrameRuntime] = [],
        nodeTypes: [any NodeType] = [],
        frameNodes: [PropertyObject] = [],
        images: MockImageRuntime = MockImageRuntime(),
        hostClock: ManualHostClock? = nil,
        configure: (inout EngineConfiguration) -> Void = { _ in }
    ) {
        self.hostClock = hostClock
        self.runtime = runtime
        self.images = images
        self.videoDecoders = videoDecoders
        self.audioDecoders = audioDecoders
        self.subtitleDecoders = subtitleDecoders
        self.subtitleRenderers = subtitleRenderers
        let clock: any HostClock = hostClock ?? SystemHostClock()
        outputs = MockAudioOutputFactory(
            staleHostTime: staleAudioHostTime,
            failsToMake: audioOutputFails,
            passthrough: passthrough,
            hostClock: clock
        )
        presenters = MockPresenterFactory(
            vsyncInterval: vsyncInterval,
            frameRateRequestDelay: frameRateRequestDelay,
            frameRateGate: frameRateGate,
            hostClock: clock
        )
        let mocks = RegistrationOwner(id: "mocks")
        store.add(mocks)
        let registrar = store.makeRegistrar(owner: mocks)
        do {
            for source in mediaSources { try registrar.register(source) }
            try registrar.register(demuxer ?? MockDemuxerFactory(media: media))
            for decoder in videoDecoders { try registrar.register(decoder) }
            for decoder in audioDecoders { try registrar.register(decoder) }
            for decoder in subtitleDecoders { try registrar.register(decoder) }
            for renderer in subtitleRenderers { try registrar.register(renderer) }
            try registrar.register(outputs)
            try registrar.register(images)
            if withDisplay {
                try registrar.register(presenters)
                try registrar.register(runtime)
            }
            for node in nodes { try registrar.register(node) }
            for runtime in frameRuntimes { try registrar.register(runtime) }
            for type in nodeTypes { try registrar.register(type) }
        } catch {
            preconditionFailure("A new registrar is never revoked: \(error)")
        }
        var configuration = EngineConfiguration()
        configuration.positionInterval = 0.02
        configure(&configuration)
        session = PlayerSession(
            store: store,
            player: player,
            configuration: configuration,
            hostClock: clock
        )
        setFrameNodes(frameNodes)
        eventToken = player.onEvent { [weak self] in self?.events.append($0) }
    }

    /// `render.frame-nodes`, which takes any list.
    func setFrameNodes(_ entries: [PropertyObject]) {
        do {
            try player.set(.renderFrameNodes, to: entries)
        } catch {
            preconditionFailure("render.frame-nodes rejected \(entries): \(error)")
        }
    }

    func start(paused: Bool = false) async throws {
        if !store.presenterFactories.isEmpty {
            try await session.attach(PresentationSurface(NSObject()))
        }
        try await player.execute(.load, LoadRequest(URL(string: "mock://clip")!, paused: paused))
    }

    var renders: Int { runtime.renders.count.load(ordering: .relaxed) }
    /// Decoders made and not yet released.
    var liveDecoders: Int {
        videoDecoders.reduce(0) { $0 + $1.counters.live.load(ordering: .relaxed) }
            + audioDecoders.reduce(0) { $0 + $1.counters.live.load(ordering: .relaxed) }
    }
    var position: Double { player.value(of: .playbackPosition).seconds }

    /// Polls `condition` on the main actor until it holds or `timeout` passes.
    func wait(timeout: Double = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(timeout)
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    /// What a failed `wait` saw, for flakes that only fail under load.
    var waitContext: Comment {
        "state \(session.state), position \(position), audio decoder \(session.activeComponents.audioDecoder ?? "nil"), events \(events)"
    }

    /// Advances the virtual `hostClock` in `step` ms steps until `condition` holds or `limit` ms of host time passed.
    /// Yields between steps so the monitor and data-plane threads catch up.
    func advance(step: Double = 5, limit: Double = 2000, until condition: () -> Bool) async -> Bool {
        guard let hostClock else { return false }
        var elapsed = 0.0
        while !condition() {
            guard elapsed < limit else { return false }
            hostClock.advance(milliseconds: step)
            elapsed += step
            try? await Task.sleep(for: .milliseconds(1))
        }
        return true
    }

    /// Advances the virtual `hostClock` until `condition` holds, no faster than the audio output pulls and, with `frames`,
    /// the display shows the frame of the moment, so a late thread delays the test but neither audio nor frames.
    func playAudio(frames: Bool = false, until condition: () -> Bool) async -> Bool {
        guard let hostClock else { return false }
        while !condition() {
            let keepsUp = {
                guard let next = self.outputs.last?.nextPull, next > hostClock.now() else { return false }
                // One frame at 30 fps and a pull.
                let shown = MediaTime(nanoseconds: self.runtime.renders.lastPTS.load(ordering: .acquiring))
                return !frames || self.renders > 0 && (min(self.session.position, self.lastFrame) - shown).seconds < 0.045
            }
            guard await wait({ condition() || keepsUp() }) else { return false }
            hostClock.advance(nanoseconds: MockAudioOutput.period)
            try? await Task.sleep(for: .milliseconds(1))
        }
        return true
    }

    /// PTS of the last frame, which stays on screen until the media ends.
    private var lastFrame: MediaTime {
        (player.value(of: .playbackDuration) ?? session.position) - MediaTime(value: 1, timescale: Int32(MockMedia.frameRate))
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct PlayerSessionTests {
    @Test func lifecycleLoadPlaySeekPauseEnd() async throws {
        let harness = Harness(media: MockMedia(duration: 1.5))
        try await harness.start()
        let session = harness.session

        #expect(await harness.wait { session.state == .playing && harness.position > 0.2 && harness.renders > 4 })
        #expect(try harness.events.first == .fileLoaded(#require(URL(string: "mock://clip"))))
        #expect(harness.events.contains(.playbackRestart))
        #expect(harness.player.value(of: .playbackDuration) == MediaTime(value: 45, timescale: 30))
        #expect(harness.renders > 3)
        #expect(session.activeComponents.videoDecoder == "mock-hw")
        #expect(session.displayPlan?.passes.count == 1)
        let statistics = harness.player.statistics
        let display = try #require(statistics.display, "The paired runtime reports its connection")
        #expect(statistics.planPassCount == 1)
        #expect(display.framesSubmitted > 3 && display.lastPassCount == statistics.planPassCount)
        #expect(statistics.playback.framesRendered > 3)
        #expect(statistics.components == session.activeComponents)
        let video = try #require(statistics.video)
        #expect(video.source.codec == .h264 && video.source.chromaFormat == .yuv420 && video.source.bitDepth == 8)
        #expect(video.pixelFormat == "nv12" && video.isNativeLayout)
        #expect(video.output?.pixelFormat == "bgra8Unorm" && video.output?.color.toneMapping == ToneMapping.none)
        #expect(video.output?.sourceColor == session.displayPlan?.source.color)
        // 30p on the mock's 120 Hz display: 4 refreshes per frame.
        #expect(harness.presenters.last?.frameRateRange.withLock { $0 } == FrameRateRange(minimum: 30, maximum: 120, preferred: 30))

        // Exact seek: the first frame of the new generation is the one at the target.
        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 0.5), mode: .exact))
        #expect(session.state == .seeking)
        #expect(await harness.wait { session.state == .playing })
        let firstAfterSeek = harness.runtime.renders.firstPTSByGeneration.withLock { $0[2] }
        #expect(firstAfterSeek == 500_000_000)
        #expect(await harness.wait { harness.position >= 0.6 })

        // Pause: rate 0, display link stopped, no more render calls (PERF-04).
        try await harness.player.execute(.pause)
        #expect(session.state == .paused)
        let presenter = try #require(harness.presenters.last)
        #expect(await harness.wait { !presenter.active.load(ordering: .acquiring) })
        try await Task.sleep(for: .milliseconds(30))
        let rendersAtPause = harness.renders
        let positionAtPause = harness.position
        let pullsAtPause = harness.outputs.last?.pulls.load(ordering: .relaxed)
        try await Task.sleep(for: .milliseconds(200))
        #expect(harness.renders == rendersAtPause)
        #expect(harness.position == positionAtPause)
        #expect(harness.outputs.last?.pulls.load(ordering: .relaxed) == pullsAtPause, "Audio output must stop pulling while paused")

        // Play to the end.
        try await harness.player.execute(.play)
        #expect(await harness.wait { session.state == .ended })
        #expect(harness.events.last == .endFile(.endOfFile))
        #expect(harness.player.value(of: .playbackPaused))
        #expect(harness.runtime.renders.generationRegressions.load(ordering: .relaxed) == 0)
        #expect(harness.runtime.renders.lastPTS.load(ordering: .relaxed) == MediaTime(value: 44, timescale: 30).nanoseconds)

        await session.shutdown()
        #expect(session.state == .idle)
        #expect(harness.events.last == .endFile(.stopped))
    }

    /// docs/architecture/engine.md#batched-wakeups: paused, audio decodes nothing, so every seek leaves its audio packets in
    /// the ring; they are dropped at the next seek, or the ring would fill and stop the Demux thread after about ten seeks.
    @Test(arguments: [SeekMode.keyframe, .exact])
    func pausedSeeksNeverFillTheAudioPacketRing(mode: SeekMode) async throws {
        let harness = Harness(media: MockMedia(duration: 60))
        try await harness.start(paused: true)
        try #require(await harness.wait { harness.restarts == 1 })
        for index in 0..<20 {
            let target = Double(index * 7 % 50) + 0.4
            try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: target), mode: mode))
            try #require(await harness.wait { harness.restarts == index + 2 }, "Seek \(index)")
        }
        await harness.session.shutdown()
    }

    /// docs/architecture/player-api.md#commands-and-properties: each event finds the properties already updated.
    @Test func propertiesAreUpdatedBeforeEvents() async throws {
        let harness = Harness(media: MockMedia(duration: 0.3))
        let player = harness.player
        var seen: [(event: PlayerEvent, state: PlaybackState, path: String?)] = []
        let token = player.onEvent { seen.append(($0, player.value(of: .playbackState), player.value(of: .playbackPath))) }
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .ended })
        try await player.execute(.seek, SeekRequest(to: .zero))
        try await player.execute(.stop)
        token.cancel()

        func first(_ match: (PlayerEvent) -> Bool) -> (state: PlaybackState, path: String?)? {
            seen.first { match($0.event) }.map { ($0.state, $0.path) }
        }
        let loaded = first { if case .fileLoaded = $0 { true } else { false } }
        #expect(loaded?.state == .ready)
        #expect(loaded?.path == "mock://clip")
        #expect(first { $0 == .endFile(.endOfFile) }?.state == .ended)
        #expect(first { $0 == .seek(.zero) }?.state == .seeking)
        let stopped = first { $0 == .endFile(.stopped) }
        #expect(stopped?.state == .idle)
        #expect(stopped.map { $0.path == nil } == true)
        await harness.session.shutdown()
    }

    /// Without media they would only change `playback.paused`, which reads as success.
    @Test(arguments: ["play", "pause", "frame-step", "frame-step -1"])
    func transportNeedsMedia(line: String) async {
        let harness = Harness()
        await #expect(throws: PlayerError(.notLoaded)) { try await harness.player.execute(line: line) }
        #expect(!harness.player.value(of: .playbackPaused))
        await harness.session.shutdown()
    }

    /// docs/architecture/engine.md#state-machine-and-seeking: in unseekable media (a live stream), seeks and backward frame steps fail
    /// as commands while playback goes on, and a load starts where the demuxer does.
    @Test func unseekableMediaRefusesSeeks() async throws {
        let harness = Harness(media: MockMedia(duration: 3, isSeekable: false))
        let player = harness.player
        let session = harness.session
        #expect(!player.value(of: .playbackSeekable))
        try await session.attach(PresentationSurface(NSObject()))
        try await player.execute(.load, LoadRequest(#require(URL(string: "mock://clip")), start: MediaTime(seconds: 1)))
        #expect(await harness.wait { session.state == .playing && harness.position > 0.1 }, harness.waitContext)
        #expect(!player.value(of: .playbackSeekable))
        #expect(harness.position < 1, "The start is ignored")

        for line in ["seek 1", "seek 1 absolute", "frame-step -1"] {
            await #expect(throws: PlayerError(.notSeekable)) { try await player.execute(line: line) }
        }
        #expect(session.state == .playing && !player.value(of: .playbackPaused))
        let position = harness.position
        #expect(await harness.wait { harness.position > position + 0.1 }, "Playback goes on")
        try await player.execute(line: "frame-step")
        #expect(session.state == .paused)

        try await player.execute(.stop)
        #expect(!player.value(of: .playbackSeekable))
        #expect(harness.events.last == .endFile(.stopped))
        await session.shutdown()
    }

    /// Unseekable media: restarting decoding (a decoder fallback) and switching subtitles go on from the packets read next,
    /// the new generation from a keyframe, without `Demuxer.seek` (which throws, as for a live stream) failing playback.
    @Test func unseekableMediaRestartsWithoutSeeking() async throws {
        let fallback = MockVideoDecoderFactory(id: "sw", support: .software)
        let cues = MockSubtitleTrack(isDefault: false, cues: [.init(start: 0, duration: 4, text: "Live")])
        let harness = Harness(
            media: MockMedia(duration: 4, subtitles: [cues], isSeekable: false),
            videoDecoders: [MockVideoDecoderFactory(id: "hw", support: .hardware, failsAfterPackets: 10), fallback]
        )
        try await harness.start()
        let renders = harness.runtime.renders
        #expect(await harness.wait { harness.session.activeComponents.videoDecoder == "sw" }, harness.waitContext)
        #expect(await harness.wait { renders.firstPTSByGeneration.withLock { $0[2] } != nil }, harness.waitContext)
        let first = try #require(renders.firstPTSByGeneration.withLock { $0[2] })
        let frame = Int64((Double(first) * Double(MockMedia.frameRate) / 1e9).rounded())
        #expect(frame % MockMedia.keyframeInterval == 0, "Starts at a keyframe: frame \(frame)")
        #expect(frame >= 10, "Goes on, not back: frame \(frame)")

        try harness.player.set(.subTrack, to: 1)
        #expect(await harness.wait { harness.player.value(of: .subTrack) == 1 })
        let position = harness.position
        #expect(await harness.wait { harness.position > position + 0.3 }, harness.waitContext)
        #expect(harness.session.state == .playing)
        #expect(!harness.events.contains { if case .endFile = $0 { true } else { false } }, "\(harness.events)")
        #expect(renders.generationRegressions.load(ordering: .relaxed) == 0)
        await harness.session.shutdown()
    }

    @Test func seekableMediaPublishesIt() async throws {
        let harness = Harness()
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.session.state == .ready })
        #expect(harness.player.value(of: .playbackSeekable))
        await harness.session.shutdown()
    }

    /// `playback.schemes` follows the media sources registered, also after the session starts.
    @Test func schemesFollowTheStore() async throws {
        let harness = Harness()
        #expect(harness.player.value(of: .playbackSchemes) == ["mock"])
        let owner = RegistrationOwner(id: "later")
        harness.store.add(owner)
        try harness.store.makeRegistrar(owner: owner).register(FileSchemeFactory())
        #expect(harness.player.value(of: .playbackSchemes) == ["file", "mock", "smb"])
        harness.store.removeAll(ownedBy: owner)
        #expect(harness.player.value(of: .playbackSchemes) == ["mock"])
        await harness.session.shutdown()
    }

    /// docs/architecture/engine.md#core-protocols: sinks hold no decoder, so unloading releases every decoder.
    @Test func stopReleasesTheDecoders() async throws {
        let harness = Harness()
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .playing && harness.renders > 0 })
        #expect(harness.liveDecoders == 2)
        try await harness.player.execute(.stop)
        #expect(await harness.wait { harness.liveDecoders == 0 })
        #expect(harness.player.statistics.video == nil && harness.player.statistics.components == ActiveComponents())
        #expect(harness.player.statistics.sync == PlayerStatistics.Sync(), "Nothing loaded: audio")
        await harness.session.shutdown()
    }

    @Test func fallsBackWhenDecoderCannotBeCreated() async throws {
        let harness = Harness(videoDecoders: [
            MockVideoDecoderFactory(id: "broken-hw", support: .hardware, failsToMake: true),
            MockVideoDecoderFactory(id: "sw", support: .software),
        ])
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .playing && harness.renders > 0 })
        #expect(harness.session.activeComponents.videoDecoder == "sw")
        await harness.session.shutdown()
    }

    @Test func fallsBackWhenDecoderFailsMidStream() async throws {
        let fallback = MockVideoDecoderFactory(id: "sw", support: .software, outputIsNative: false)
        let harness = Harness(videoDecoders: [
            MockVideoDecoderFactory(id: "hw", support: .hardware, failsAfterPackets: 5),
            fallback,
        ])
        try await harness.start()
        #expect(await harness.wait { harness.session.activeComponents.videoDecoder == "sw" })
        #expect(harness.player.statistics.video?.isNativeLayout == false, "Reports the fallback decoder")
        #expect(await harness.wait { harness.session.state == .playing && fallback.counters.packets.load(ordering: .relaxed) > 5 })
        #expect(harness.runtime.renders.generationRegressions.load(ordering: .relaxed) == 0)
        #expect(harness.videoDecoders[0].counters.live.load(ordering: .relaxed) == 0, "The failed decoder is released")
        await harness.session.shutdown()
    }

    @Test func fallbackSkipsRevokedDecoders() async throws {
        let harness = Harness(videoDecoders: [
            MockVideoDecoderFactory(id: "hw", support: .hardware, failsAfterPackets: 12),
            MockVideoDecoderFactory(id: "sw", support: .software),
        ])
        // Ranks before "sw" at load, then goes away before the failure.
        let revoked = MockVideoDecoderFactory(id: "revoked", support: .software)
        let owner = RegistrationOwner(id: "revoked")
        harness.store.add(owner, at: .first)
        try harness.store.makeRegistrar(owner: owner).register(revoked)
        // Paused, the decoder stops at the queue's high water, before the failing packet.
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.renders == 1 })
        harness.store.removeAll(ownedBy: owner)

        try await harness.player.execute(.play)
        #expect(await harness.wait { harness.session.activeComponents.videoDecoder == "sw" })
        #expect(revoked.counters.live.load(ordering: .relaxed) == 0)
        #expect(await harness.wait { harness.session.state == .playing })
        await harness.session.shutdown()
    }

    /// docs/architecture/engine.md#decoding: a fallback decoder with another output format the runtime accepts; the
    /// display recompiles for it.
    @Test func fallbackRecompilesForAnotherOutputFormat() async throws {
        let fallback = MockVideoDecoderFactory(id: "sw", support: .software, outputFormat: .p010)
        let harness = Harness(videoDecoders: [
            MockVideoDecoderFactory(id: "hw", support: .hardware, failsAfterPackets: 5),
            fallback,
        ])
        try await harness.start()
        #expect(await harness.wait { harness.session.activeComponents.videoDecoder == "sw" })
        #expect(await harness.wait { harness.session.displayPlan?.source.pixelFormat == .p010 })
        #expect(harness.player.statistics.video?.pixelFormat == "p010")
        #expect(await harness.wait {
            harness.session.state == .playing && harness.runtime.renders.snapshot.last?.pixelFormat == VideoPixelFormat.p010.cvPixelFormat(range: .limited)
        })
        await harness.session.shutdown()
    }

    /// docs/architecture/engine.md#decoding: a decoder with no layout the runtime accepts is declined before it is made.
    @Test func loadSkipsDecodersWithoutAnAcceptedLayout() async throws {
        let harness = Harness(
            videoDecoders: [
                MockVideoDecoderFactory(id: "hw", support: .hardware, outputFormat: .p010),
                MockVideoDecoderFactory(id: "sw", support: .software),
            ],
            runtime: MockDisplayRuntime(acceptedPixelFormats: [.nv12])
        )
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .playing && harness.renders > 0 })
        #expect(harness.session.activeComponents.videoDecoder == "sw")
        #expect(harness.videoDecoders[0].counters.packets.load(ordering: .relaxed) == 0)
        #expect(harness.videoDecoders[0].counters.live.load(ordering: .relaxed) == 0)
        await harness.session.shutdown()
    }

    /// A decoder whose `outputFormat` is outside `accepting` anyway fails like one that fails to make.
    @Test func loadSkipsDecodersThatBreakTheNegotiation() async throws {
        let harness = Harness(
            videoDecoders: [
                MockVideoDecoderFactory(id: "hw", support: .hardware, outputFormat: .p010, ignoresAccepting: true),
                MockVideoDecoderFactory(id: "sw", support: .software),
            ],
            runtime: MockDisplayRuntime(acceptedPixelFormats: [.nv12])
        )
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .playing && harness.renders > 0 })
        #expect(harness.session.activeComponents.videoDecoder == "sw")
        #expect(harness.videoDecoders[0].counters.live.load(ordering: .relaxed) == 0, "Made, then released")
        await harness.session.shutdown()
    }

    /// docs/architecture/engine.md#frame-budget: a decoder holding back the most frames the contract allows loses none at the
    /// end, and learns how many frames the core holds.
    @Test func longestOutputDelayLosesNoFrame() async throws {
        let decoder = MockVideoDecoderFactory(id: "hw", outputDelay: VideoDecoderLimits.maxOutputDelay)
        let harness = Harness(media: MockMedia(duration: 1.5), videoDecoders: [decoder])
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(harness.player.statistics.playback.framesOverflowed == 0)
        #expect(harness.runtime.renders.lastPTS.load(ordering: .relaxed) == MediaTime(value: 44, timescale: 30).nanoseconds)
        // Queued (high water, the delay, an exact seek's held frame), on the GPU, and on screen.
        let held = EngineConfiguration().videoFrameHighWater + VideoDecoderLimits.maxOutputDelay + 1 + harness.runtime.maxFramesInFlight + 1
        #expect(decoder.counters.heldFrames.load(ordering: .relaxed) == held)
        await harness.session.shutdown()
    }

    /// A decoder delaying more than `VideoDecoderLimits.maxOutputDelay` could overflow the queue; it fails like one that
    /// fails to make.
    @Test func loadSkipsDecodersDelayingTooLong() async throws {
        let harness = Harness(videoDecoders: [
            MockVideoDecoderFactory(id: "hw", support: .hardware, outputDelay: VideoDecoderLimits.maxOutputDelay + 1),
            MockVideoDecoderFactory(id: "sw", support: .software),
        ])
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .playing && harness.renders > 0 })
        #expect(harness.session.activeComponents.videoDecoder == "sw")
        #expect(harness.videoDecoders[0].counters.live.load(ordering: .relaxed) == 0, "Made, then released")
        await harness.session.shutdown()
    }

    @Test func failsWithEveryReasonWhenNoDecoderRemains() async throws {
        let harness = Harness(
            videoDecoders: [
                MockVideoDecoderFactory(id: "hw", support: .hardware, failsAfterPackets: 5),
                MockVideoDecoderFactory(id: "sw", support: .software, outputFormat: .p010),
            ],
            runtime: MockDisplayRuntime(acceptedPixelFormats: [.nv12])
        )
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .error })
        guard case .endFile(.error(let error)) = harness.events.last else {
            Issue.record("Expected endFile(.error), got \(String(describing: harness.events.last))")
            return
        }
        #expect(error.code == .decodeFailed)
        #expect(error.detail.contains("hw: corrupt"))
        #expect(error.detail.contains("sw: no accepted layout for p010"))
        #expect(harness.player.value(of: .playbackError) == error)
        #expect(harness.session.activeComponents.videoDecoder == nil)
        await harness.session.shutdown()
    }

    /// docs/architecture/engine.md#decoding: with no decoder for either track, the error lists why each factory declined
    /// or failed.
    @Test func noPlayableTrackListsEveryReason() async throws {
        let harness = Harness(
            videoDecoders: [
                MockVideoDecoderFactory(id: "hw", support: .none(reason: "4:0:0 is not supported")),
                MockVideoDecoderFactory(id: "sw", support: .software, failsToMake: true),
            ],
            audioDecoders: [MockAudioDecoderFactory(failsToMake: true)]
        )
        do {
            try await harness.start()
            Issue.record("Loaded without a decoder")
        } catch let error as PlayerError {
            #expect(error.code == .noPlayableTrack)
            #expect(error.detail == [
                "audio decoder: mock-audio-decoder: mock-audio-decoder cannot decode",
                "video decoder: sw: sw cannot decode",
                "video decoder: hw: 4:0:0 is not supported",
            ].joined(separator: "; "))
        }
        await harness.session.shutdown()
    }

    /// docs/architecture/engine.md#decoding: the final error also lists the decoders that failed at load.
    @Test func fallbackErrorListsTheDecodersThatFailedAtLoad() async throws {
        let harness = Harness(videoDecoders: [
            MockVideoDecoderFactory(id: "broken-hw", support: .hardware, failsToMake: true),
            MockVideoDecoderFactory(id: "sw", support: .software, failsAfterPackets: 5),
        ])
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .error })
        let error = try #require(harness.player.value(of: .playbackError))
        #expect(error.code == .decodeFailed)
        #expect(error.detail == "video decoder: broken-hw: broken-hw cannot decode; sw: corrupt")
        await harness.session.shutdown()
    }

    @Test func audioFallbackErrorListsTheDecodersThatFailedAtLoad() async throws {
        let harness = Harness(
            media: MockMedia(duration: 1),
            audioDecoders: [
                MockAudioDecoderFactory(id: "audio-a", failsToMake: true),
                MockAudioDecoderFactory(id: "audio-b", failsAfterPackets: 5),
            ],
            withDisplay: false
        )
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .error }, harness.waitContext)
        let error = try #require(harness.player.value(of: .playbackError))
        #expect(error.code == .decodeFailed)
        #expect(error.detail == "audio decoder: audio-a: audio-a cannot decode; audio-b: corrupt")
        await harness.session.shutdown()
    }

    /// docs/codecs.md#playback-rules: without an audio output, the video plays alone on host time.
    @Test func noAudioOutputPlaysVideoAlone() async throws {
        // Outlasts the wait for playback: a busy main actor may first look after 1 s.
        let harness = Harness(media: MockMedia(duration: 3), audioOutputFails: true)
        try await harness.start()
        try #require(await harness.wait { harness.session.state == .playing && harness.position > 0.3 }, harness.waitContext)
        #expect(harness.session.activeComponents.audioOutput == nil)
        #expect(harness.session.activeComponents.audioDecoder == nil)
        #expect(harness.liveDecoders == 1, "No audio decoder without an output")
        #expect(await harness.wait { harness.session.state == .ended }, harness.waitContext)
        await harness.session.shutdown()
    }

    @Test func noAudioOutputForAudioOnlyListsItsReason() async {
        let harness = Harness(media: MockMedia(hasVideo: false), audioOutputFails: true)
        await #expect(throws: PlayerError(.noPlayableTrack, detail: "audio output: mock-audio-output: no output device")) {
            try await harness.start()
        }
        await harness.session.shutdown()
    }

    /// `ActiveComponents.mediaSource` is the factory that opened the URL, not the first for its scheme.
    @Test func reportsTheMediaSourceThatOpened() async throws {
        let harness = Harness(mediaSources: [MockSourceFactory(id: "broken", failsToOpen: true), MockSourceFactory()])
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .playing })
        #expect(harness.session.activeComponents.mediaSource == "mock-source")
        await harness.session.shutdown()
    }

    /// docs/architecture/engine.md#decoding: a reset keeps the decoder, which is flushed and decodes again from the
    /// keyframe before the position, exactly, in a new generation. Not a seek: no `seek` event or `seeking` state.
    @Test func resetKeepsTheDecoderAndDecodesAgainExactly() async throws {
        let hardware = MockVideoDecoderFactory(id: "hw", support: .hardware, resetsAtPackets: [10])
        let software = MockVideoDecoderFactory(id: "sw", support: .software)
        let media = MockMedia(duration: 3)
        let demuxer = MockDemuxerFactory(media: media)
        let harness = Harness(media: media, demuxer: demuxer, videoDecoders: [hardware, software])
        var states: [PlaybackState] = []
        let token = harness.player.observe(.playbackState) { states.append($0) }
        try await harness.start()
        let renders = harness.runtime.renders
        #expect(await harness.wait { harness.session.state == .playing && renders.firstPTSByGeneration.withLock { $0[2] } != nil })
        let first = try #require(renders.firstPTSByGeneration.withLock { $0[2] })
        let shown = renders.snapshot.last { $0.generation == 1 }?.pts.nanoseconds ?? 0
        let position = try #require(demuxer.seeks.targets.withLock { $0.last }).nanoseconds
        // Exact: the new generation starts with the frame at the position, not the keyframe before it. The position is
        // not before the frame on screen (drawn ahead by the presentation latency), but may be past it: the clock goes
        // on while the frames queued before the reset run out, until the main actor handles it.
        let frame = MediaTime(value: 1, timescale: 30).nanoseconds
        #expect(first <= position && position < first + frame, "\(first) for \(position)")
        #expect(first >= shown - 2 * frame, "\(first) after \(shown)")
        #expect(!harness.events.contains { if case .seek = $0 { true } else { false } })
        #expect(!states.contains(.seeking))
        token.cancel()
        #expect(harness.session.activeComponents.videoDecoder == "hw")
        #expect(hardware.counters.resets.load(ordering: .relaxed) == 1)
        #expect(hardware.counters.flushes.load(ordering: .relaxed) >= 1)
        #expect(hardware.counters.live.load(ordering: .relaxed) == 1, "Kept, not replaced")
        #expect(software.counters.live.load(ordering: .relaxed) == 0)
        #expect(await harness.wait { harness.position > MediaTime(nanoseconds: first).seconds + 0.2 })
        #expect(renders.generationRegressions.load(ordering: .relaxed) == 0)
        await harness.session.shutdown()
    }

    /// A decoder that asks for another reset before a frame of the generation its reset started cannot go on.
    @Test func resetAgainBeforeAFrameFallsBack() async throws {
        let harness = Harness(media: MockMedia(duration: 3), videoDecoders: [
            MockVideoDecoderFactory(id: "hw", support: .hardware, resetsAtPackets: [10, 11]),
            MockVideoDecoderFactory(id: "sw", support: .software),
        ])
        try await harness.start()
        #expect(await harness.wait { harness.session.activeComponents.videoDecoder == "sw" })
        #expect(await harness.wait { harness.session.state == .playing && harness.videoDecoders[1].counters.packets.load(ordering: .relaxed) > 5 })
        #expect(harness.videoDecoders[0].counters.live.load(ordering: .relaxed) == 0)
        await harness.session.shutdown()
    }

    /// Threads start in `build`, so the failure reaches the control plane while `load` is held in `setUpDisplay`.
    @Test(arguments: [false, true])
    func fallsBackWhenDecoderFailsDuringLoad(paused: Bool) async throws {
        let harness = Harness(
            videoDecoders: [
                MockVideoDecoderFactory(id: "hw", support: .hardware, failsAfterPackets: 0),
                MockVideoDecoderFactory(id: "sw", support: .software),
            ],
            frameRateRequestDelay: 0.1
        )
        try await harness.start(paused: paused)
        #expect(await harness.wait { harness.session.activeComponents.videoDecoder == "sw" })
        #expect(await harness.wait { harness.session.state == (paused ? .ready : .playing) && harness.renders > 0 })
        #expect(harness.runtime.renders.generationRegressions.load(ordering: .relaxed) == 0)
        await harness.session.shutdown()
    }

    /// docs/architecture/player-api.md#errors: the reason a source words in the app's language reaches the user, both when it
    /// cannot connect and when a read fails mid-playback; the detail stays English.
    @Test func sourceFailuresCarryTheirReason() async throws {
        let unreachable = Harness(mediaSources: [MockSourceFactory(connectError: MockError(description: "dns", errorDescription: "No server"))])
        await #expect(throws: PlayerError(.cannotOpen, detail: "mock://clip; mock-source: dns", failureReason: "No server")) {
            try await unreachable.start()
        }
        await unreachable.session.shutdown()

        // A demuxer failing on a source's error, e.g. an HLS segment's: the media cannot be opened, whatever its format.
        let segment = Harness(demuxer: FailingDemuxerFactory(error: MockError(description: "segment: HTTP 404", errorDescription: "Not found")))
        await #expect(throws: PlayerError(.cannotOpen, detail: "mock://clip; failing-demuxer: segment: HTTP 404", failureReason: "Not found")) {
            try await segment.start()
        }
        await segment.session.shutdown()

        let dropped = Harness(media: MockMedia(duration: 3, readFailsAt: 1, readFailureReason: "Connection lost"))
        try await dropped.start()
        #expect(await dropped.wait { dropped.session.state == .error })
        #expect(dropped.events.last == .endFile(.error(PlayerError(.readFailed, detail: "read failed", failureReason: "Connection lost"))))
        await dropped.session.shutdown()
    }

    /// During load (pending until loaded) and mid-playback; not an end of file.
    @Test(arguments: [0.2, 1.5])
    func demuxErrorFailsThePlayback(at time: Double) async throws {
        let harness = Harness(media: MockMedia(duration: 3, readFailsAt: time))
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .error })
        #expect(harness.events.last == .endFile(.error(PlayerError(.readFailed, detail: "read failed"))))
        #expect(!harness.events.contains(.endFile(.endOfFile)))
        #expect(await harness.wait { harness.liveDecoders == 0 })
        await harness.session.shutdown()
    }

    @Test func audioDecodeErrorFallsBackToTheNextDecoder() async throws {
        let fallback = MockAudioDecoderFactory(id: "audio-b")
        let harness = Harness(
            media: MockMedia(duration: 3),
            audioDecoders: [MockAudioDecoderFactory(id: "audio-a", failsAfterPackets: 20), fallback]
        )
        try await harness.start()
        #expect(await harness.wait { harness.session.activeComponents.audioDecoder == "audio-b" }, harness.waitContext)
        #expect(await harness.wait { harness.session.state == .playing && harness.outputs.last?.peak == 0.25 }, harness.waitContext)
        #expect(harness.audioDecoders[0].counters.live.load(ordering: .relaxed) == 0, "The failed decoder is released")
        await harness.session.shutdown()
    }

    /// The audio track is dropped (docs/codecs.md#playback-rules): video plays on host time, also after a seek.
    @Test func audioDecodeErrorWithoutFallbackPlaysVideoAlone() async throws {
        // Outlasts the wait for playback: a busy main actor may first look after 1 s.
        let harness = Harness(media: MockMedia(duration: 3), audioDecoders: [MockAudioDecoderFactory(failsAfterPackets: 5)])
        try await harness.start()
        try #require(await harness.wait { harness.session.state == .playing && harness.position > 0.3 }, harness.waitContext)
        #expect(await harness.wait { harness.session.activeComponents.audioDecoder == nil }, harness.waitContext)
        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 0.2), mode: .exact))
        #expect(await harness.wait { harness.session.state == .ended }, harness.waitContext)
        #expect(harness.events.last == .endFile(.endOfFile))
        #expect(harness.runtime.renders.lastPTS.load(ordering: .relaxed) == MediaTime(value: 89, timescale: 30).nanoseconds)
        await harness.session.shutdown()
    }

    @Test func audioOnlyFailsWhenNoAudioDecoderRemains() async throws {
        let harness = Harness(
            media: MockMedia(duration: 1),
            audioDecoders: [MockAudioDecoderFactory(id: "audio-a", failsAfterPackets: 5)],
            withDisplay: false
        )
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .error }, harness.waitContext)
        guard case .endFile(.error(let error)) = harness.events.last else {
            Issue.record("Expected endFile(.error), got \(String(describing: harness.events.last))")
            return
        }
        #expect(error.code == .decodeFailed)
        #expect(error.detail.contains("audio-a: corrupt"))
        await harness.session.shutdown()
    }

    /// docs/architecture/audio.md#audio-graph: a device with another format gets a decoder resampling to it, decoding again from
    /// the position, so the output never converts.
    @Test(arguments: [false, true])
    func audioOutputFormatChangeRenewsTheDecoder(paused: Bool) async throws {
        let harness = Harness(media: MockMedia(duration: 3))
        try await harness.start(paused: paused)
        let session = harness.session
        #expect(await harness.wait { session.state == (paused ? .ready : .playing) && harness.renders > 0 })
        let output = try #require(harness.outputs.last)
        let decoders = harness.audioDecoders[0].counters
        let device = PCMFormat(sampleRate: 44_100, channelCount: 1)

        output.changeDevice(to: device)
        #expect(await harness.wait { output.format == device })
        #expect(await harness.wait { decoders.outputs.withLock { $0 } == [PCMFormat(sampleRate: 48_000, channelCount: 2), device] })
        #expect(await harness.wait { decoders.live.load(ordering: .relaxed) == 1 }, "The old decoder is released")
        // Decoded again from the position in a new generation, shown although paused; not a seek.
        #expect(await harness.wait { harness.runtime.renders.firstPTSByGeneration.withLock { $0[2] } != nil })
        #expect(!harness.events.contains { if case .seek = $0 { true } else { false } })
        #expect(session.state == (paused ? .ready : .playing))
        if paused { try await harness.player.execute(.play) }
        let pulls = output.audiblePulls.load(ordering: .relaxed)
        #expect(await harness.wait { output.audiblePulls.load(ordering: .relaxed) > pulls + 10 && output.peak == 0.25 })
        #expect(session.state == .playing)
        #expect(harness.runtime.renders.generationRegressions.load(ordering: .relaxed) == 0)
        await session.shutdown()
    }

    /// After the end, a renewed decoder decodes the end again, and playback stays `ended`.
    @Test func audioOutputFormatChangeAfterTheEndStaysEnded() async throws {
        let harness = Harness(media: MockMedia(duration: 0.3))
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .ended })
        let events = harness.events.count
        let output = try #require(harness.outputs.last)
        output.changeDevice(to: PCMFormat(sampleRate: 44_100, channelCount: 1))
        #expect(await harness.wait { harness.audioDecoders[0].counters.outputs.withLock { $0.count } == 2 })
        try await Task.sleep(for: .milliseconds(100))
        #expect(harness.session.state == .ended)
        #expect(harness.events.count == events, "No seek, restart, or end")

        // Playing again starts over.
        try await harness.player.execute(.play)
        #expect(await harness.wait { harness.session.state == .ended && harness.events.count { $0 == .endFile(.endOfFile) } == 2 })
        await harness.session.shutdown()
    }

    @Test func unchangedAudioOutputFormatKeepsTheDecoder() async throws {
        let harness = Harness(media: MockMedia(duration: 3))
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .playing && harness.outputs.last?.peak == 0.25 })
        let output = try #require(harness.outputs.last)

        output.changeDevice(to: output.format)
        try await Task.sleep(for: .milliseconds(100))
        let pulls = output.audiblePulls.load(ordering: .relaxed)
        #expect(await harness.wait { output.audiblePulls.load(ordering: .relaxed) > pulls + 3 }, "Still playing")
        #expect(harness.audioDecoders[0].counters.outputs.withLock { $0.count } == 1)
        #expect(!harness.events.contains { if case .seek = $0 { true } else { false } })
        await harness.session.shutdown()
    }

    /// F3: a format change during a decoder fallback runs after it, from the decoder it chose, on the one Audio decode
    /// thread.
    @Test func audioOutputFormatChangeWaitsForADecoderFallback() async throws {
        let gate = MockGate()
        let fallback = MockAudioDecoderFactory(id: "audio-b", makeGate: gate)
        let harness = Harness(
            media: MockMedia(duration: 3),
            audioDecoders: [MockAudioDecoderFactory(id: "audio-a", failsAfterPackets: 20), fallback]
        )
        try await harness.start()
        // The fallback is making its decoder.
        #expect(await harness.wait { gate.arrivals.load(ordering: .relaxed) == 1 })
        let output = try #require(harness.outputs.last)
        let device = PCMFormat(sampleRate: 44_100, channelCount: 1)
        output.changeDevice(to: device)
        // Time for a format change running alongside the fallback to finish.
        try await Task.sleep(for: .milliseconds(100))
        gate.open()

        let stereo = PCMFormat(sampleRate: 48_000, channelCount: 2)
        #expect(await harness.wait { fallback.counters.outputs.withLock { $0 } == [stereo, device] })
        #expect(harness.audioDecoders[0].counters.outputs.withLock { $0 } == [stereo], "The failed decoder is skipped")
        #expect(await harness.wait { harness.session.state == .playing && output.format == device && output.peak == 0.25 })
        #expect(await harness.wait { fallback.counters.live.load(ordering: .relaxed) == 1 })
        #expect(await harness.wait { Self.runningAudioDecodeThreads(harness) == 1 })
        await harness.session.shutdown()
    }

    /// F3: a second format change before the first is done (`AVAudioEngineOutput` may report one device switch twice)
    /// finds the format adopted.
    @Test func repeatedAudioOutputFormatChangeRenewsTheDecoderOnce() async throws {
        let harness = Harness(media: MockMedia(duration: 3))
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .playing && harness.outputs.last?.peak == 0.25 })
        let output = try #require(harness.outputs.last)
        let decoders = harness.audioDecoders[0].counters
        let device = PCMFormat(sampleRate: 44_100, channelCount: 1)

        output.changeDevice(to: device)
        output.changeDevice(to: device)
        #expect(await harness.wait { decoders.outputs.withLock { $0.count } >= 2 })
        try await Task.sleep(for: .milliseconds(100))
        #expect(decoders.outputs.withLock { $0 } == [PCMFormat(sampleRate: 48_000, channelCount: 2), device])
        #expect(await harness.wait { decoders.live.load(ordering: .relaxed) == 1 })
        #expect(await harness.wait { Self.runningAudioDecodeThreads(harness) == 1 })
        let pulls = output.audiblePulls.load(ordering: .relaxed)
        #expect(await harness.wait { output.audiblePulls.load(ordering: .relaxed) > pulls + 10 && output.peak == 0.25 })
        await harness.session.shutdown()
    }

    /// Threads that decoded audio for `harness` and still run; others' threads may run in parallel tests.
    static func runningAudioDecodeThreads(_ harness: Harness) -> Int {
        let decoded = harness.audioDecoders.reduce(into: Set<UInt64>()) { $0.formUnion($1.counters.decodeThreads.withLock { $0 }) }
        let running = Set(((try? ThreadSampler.sample()) ?? []).map(\.id))
        return decoded.intersection(running).count
    }

    @Test func stopDuringDisplaySetUpCancelsTheLoad() async throws {
        let harness = Harness(frameRateRequestDelay: 0.3)
        let url = try #require(URL(string: "mock://clip"))
        try await harness.session.attach(PresentationSurface(NSObject()))
        let load = Task { try await harness.player.execute(.load, LoadRequest(url)) }
        // The first frame-rate request is made inside `setUpDisplay`, after the data-plane threads started.
        #expect(await harness.wait { harness.presenters.last?.frameRateRequests.load(ordering: .relaxed) == 1 })

        try await harness.player.execute(.stop)
        await #expect(throws: CancellationError.self) { try await load.value }
        #expect(harness.session.state == .idle)

        // The session still loads normally afterwards.
        try await harness.player.execute(.load, LoadRequest(url))
        #expect(await harness.wait { harness.session.state == .playing && harness.renders > 0 })
        await harness.session.shutdown()
    }

    /// docs/architecture/engine.md#interruption: a stop or a newer load cancels a load stalled opening its media, in the source's
    /// connect or the demuxer's first read, whether a first load (opened inside `build`) or one replacing the media loaded
    /// (opened before unloading it).
    @Test(arguments: [StallingSource.Stall.connect, .read], [false, true])
    func supersedingCancelsAStalledOpen(stall: StallingSource.Stall, replacing: Bool) async throws {
        for byStop in [false, true] {
            try await supersedeStalledOpen(stall: stall, replacing: replacing, byStop: byStop)
        }
    }

    private func supersedeStalledOpen(stall: StallingSource.Stall, replacing: Bool, byStop: Bool) async throws {
        let stalling = StallingSourceFactory(source: StallingSource(stall: stall))
        // `mock:` URLs open with the mock source, registered first; `file:` URLs stall.
        let harness = Harness(
            mediaSources: [MockSourceFactory(), stalling],
            demuxer: ReadingDemuxerFactory(media: MockMedia(duration: 5))
        )
        let clip = try #require(URL(string: "mock://clip"))
        try await harness.session.attach(PresentationSurface(NSObject()))
        if replacing { try await harness.player.execute(.load, LoadRequest(clip)) }
        let load = Task { try await harness.player.execute(.load, LoadRequest(URL(filePath: "/stalling.mock"))) }
        try #require(await harness.wait { stalling.source.isBlocked.load(ordering: .acquiring) })

        if byStop {
            try await harness.player.execute(.stop)
        } else {
            try await harness.player.execute(.load, LoadRequest(clip))
        }
        #expect(await harness.wait { stalling.source.isCancelled })
        // Ends the stall if the session did not, so the test fails rather than hangs.
        stalling.source.cancel()
        await #expect(throws: CancellationError.self) { try await load.value }
        #expect(await harness.wait { harness.session.state == (byStop ? .idle : .playing) })
        #expect(!harness.events.contains { if case .endFile(.error) = $0 { true } else { false } })
        await harness.session.shutdown()
    }

    /// docs/architecture/engine.md#interruption: a stop while the display binds stops the pipeline at once, so a Demux read
    /// stalled on I/O returns before the binding does.
    @Test func stopWhileBindingCancelsAStalledRead() async throws {
        let stalling = StallingSourceFactory()
        let demuxer = PacketReadingDemuxerFactory()
        let gate = MockGate()
        let harness = Harness(mediaSources: [stalling], demuxer: demuxer, frameRateGate: gate)
        try await harness.session.attach(PresentationSurface(NSObject()))
        let load = Task { try await harness.player.execute(.load, LoadRequest(URL(filePath: "/stalling.mock"))) }
        // The threads start before the display binds; the first frame-rate request is made while it binds.
        try #require(await harness.wait {
            gate.arrivals.load(ordering: .relaxed) == 1 && stalling.source.isBlocked.load(ordering: .acquiring)
        })

        try await harness.player.execute(.stop)
        #expect(await harness.wait { demuxer.failedReads.load(ordering: .acquiring) == 1 })
        gate.open()
        await #expect(throws: CancellationError.self) { try await load.value }
        #expect(harness.session.state == .idle)
        await harness.session.shutdown()
    }

    /// A load issued while the presenter is still attaching waits for it instead of loading without video.
    @Test func loadWaitsForAPendingAttach() async throws {
        let harness = Harness()
        let attach = Task.immediate { try await harness.session.attach(PresentationSurface(NSObject())) }
        try await harness.player.execute(.load, LoadRequest(#require(URL(string: "mock://clip"))))
        #expect(harness.session.activeComponents.presenter == "mock-presenter")
        #expect(harness.session.activeComponents.videoDecoder == "mock-hw")
        try await attach.value
        #expect(await harness.wait { harness.renders > 0 })
        await harness.session.shutdown()
    }

    @Test func commandsFailAfterShutdown() async throws {
        let harness = Harness()
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .playing })
        await harness.session.shutdown()
        let url = try #require(URL(string: "mock://clip"))
        await #expect(throws: CommandError.unknownCommand(CommandKey<LoadRequest>.load.name)) {
            try await harness.player.execute(.load, LoadRequest(url))
        }
        await #expect(throws: PlayerError(.shutDown)) { try await harness.session.attach(PresentationSurface(NSObject())) }
        #expect(harness.session.state == .idle)
        #expect(harness.session.engineThreadIDs.isEmpty)
        // Idempotent.
        await harness.session.shutdown()
    }

    /// The load is opening the new media when the session shuts down; it must not build a pipeline afterwards.
    @Test func loadDuringShutdownBuildsNothing() async throws {
        let harness = Harness()
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .playing && harness.renders > 0 })
        let url = try #require(URL(string: "mock://clip"))
        let load = Task { try await harness.player.execute(.load, LoadRequest(url)) }
        // Lets the load start unloading.
        await Task.yield()
        await harness.session.shutdown()
        await #expect(throws: PlayerError(.shutDown)) { try await load.value }
        #expect(harness.session.state == .idle)
        #expect(harness.session.engineThreadIDs.isEmpty)
        #expect(await harness.wait { harness.liveDecoders == 0 })
    }

    /// docs/architecture/player-api.md#commands-and-properties: the media is replaced only once the new one opens.
    @Test func failedOpenKeepsTheCurrentMedia() async throws {
        let harness = Harness(media: MockMedia(duration: 3))
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .playing && harness.position > 0.1 })
        let events = harness.events.count

        let missing = try #require(URL(string: "file:///missing.mp4"))
        let failure = PlayerError(.cannotOpen, detail: "/missing.mp4; no media source for file URLs")
        await #expect(throws: failure) {
            try await harness.player.execute(.load, LoadRequest(missing))
        }
        #expect(harness.session.state == .playing)
        #expect(harness.player.value(of: .playbackPath) == "mock://clip")
        #expect(harness.player.value(of: .playbackError) == nil)
        #expect(harness.events.count == events, "No event: the current media plays on")
        let position = harness.position
        #expect(await harness.wait { harness.position > position + 0.1 })
        await harness.session.shutdown()
    }

    @Test func failedLoadWithoutMediaFails() async throws {
        let harness = Harness()
        let missing = try #require(URL(string: "file:///missing.mp4"))
        let failure = PlayerError(.cannotOpen, detail: "/missing.mp4; no media source for file URLs")
        await #expect(throws: failure) {
            try await harness.player.execute(.load, LoadRequest(missing))
        }
        #expect(harness.session.state == .error)
        #expect(harness.player.value(of: .playbackState) == .error)
        #expect(harness.player.value(of: .playbackError) == failure)
        #expect(harness.player.value(of: .playbackPath) == nil)
        #expect(harness.player.value(of: .playbackDuration) == nil)
        #expect(harness.events.last == .endFile(.error(failure)))

        // `stop` clears the failure.
        try await harness.player.execute(.stop)
        #expect(harness.player.value(of: .playbackState) == .idle)
        #expect(harness.player.value(of: .playbackError) == nil)
        await harness.session.shutdown()
    }

    /// `load` writes its `paused` argument, so a new file plays even after the previous one ended (which set
    /// `playback.paused`).
    @Test func loadSetsPaused() async throws {
        let harness = Harness(media: MockMedia(duration: 0.3))
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(harness.player.value(of: .playbackPaused))

        let url = try #require(URL(string: "mock://clip"))
        try await harness.player.execute(.load, LoadRequest(url))
        #expect(!harness.player.value(of: .playbackPaused))
        #expect(await harness.wait { harness.session.state == .playing })

        try await harness.player.execute(.load, LoadRequest(url, paused: true))
        #expect(harness.player.value(of: .playbackPaused))
        #expect(harness.session.state == .ready)
        await harness.session.shutdown()
    }

    @Test func pausedLoadShowsOneFrameThenIdles() async throws {
        let harness = Harness()
        try await harness.start(paused: true)
        let presenter = try #require(harness.presenters.last)
        #expect(await harness.wait { harness.renders == 1 && !presenter.active.load(ordering: .acquiring) })
        #expect(harness.session.state == .ready)
        #expect(harness.outputs.last?.pulls.load(ordering: .relaxed) == 0)

        // Seek while paused: one new frame, then idle again.
        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 0.4), mode: .keyframe))
        #expect(await harness.wait { harness.session.state == .ready && harness.renders == 2 })
        #expect(await harness.wait { !presenter.active.load(ordering: .acquiring) })
        // Keyframe seek lands on frame 10 (0.333 s); position follows the frame on screen.
        #expect(harness.runtime.renders.lastPTS.load(ordering: .relaxed) == MediaTime(value: 10, timescale: 30).nanoseconds)
        #expect(harness.player.value(of: .playbackPosition).nanoseconds == MediaTime(value: 10, timescale: 30).nanoseconds)
        try await Task.sleep(for: .milliseconds(100))
        #expect(harness.renders == 2)
        await harness.session.shutdown()
    }

    /// The monitor waits on the session's `HostClock`: with a virtual clock it polls only when the clock advances.
    @Test func monitorPollsOnTheHostClock() async throws {
        let hostClock = ManualHostClock()
        let harness = Harness(hostClock: hostClock)
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.renders == 1 && hostClock.sleeperCount == 1 })
        #expect(!harness.events.contains(.playbackRestart), "No poll before the host clock reaches the interval")

        hostClock.advance(milliseconds: EngineConfiguration().startupPollInterval * 1000)
        #expect(await harness.wait { harness.events.contains(.playbackRestart) })
        #expect(harness.session.state == .ready)
        // Paused with nothing pending: the monitor stops (PERF-04).
        #expect(await harness.wait { hostClock.sleeperCount == 0 })
        await harness.session.shutdown()
    }

    /// docs/architecture/engine.md#state-machine-and-seeking: relative seeks add to the seek in progress and clamp to the media.
    @Test func relativeSeeksAddUpAndClamp() async throws {
        let hostClock = ManualHostClock()
        let harness = Harness(media: MockMedia(duration: 3), hostClock: hostClock)
        try await harness.start(paused: true)
        // The virtual clock holds every seek in progress until the test advances it.
        for offset in [1.0, 1, 5, -10, 0.5] {
            try await harness.player.execute(.seek, SeekRequest(by: MediaTime(seconds: offset)))
        }
        let seeks = harness.events.compactMap { if case .seek(let target) = $0 { target.seconds } else { nil } }
        #expect(seeks == [1, 2, 3, 0, 0.5])
        #expect(harness.session.state == .seeking)

        #expect(await harness.advance { harness.session.state == .ready })
        // Once restarted, the base is the position again.
        try await harness.player.execute(.seek, SeekRequest(by: MediaTime(seconds: 1)))
        #expect(harness.events.last == .seek(MediaTime(seconds: 1.5)))
        await harness.session.shutdown()
    }

    /// `LoadRequest.start`: the first frame shown is the one at the start, as after an exact seek; nothing before it renders.
    @Test func loadStartsAtPosition() async throws {
        let harness = Harness(media: MockMedia(duration: 1.5))
        try await harness.session.attach(PresentationSurface(NSObject()))
        let url = try #require(URL(string: "mock://clip"))
        var positionAtLoad: MediaTime?
        let token = harness.player.onEvent { [player = harness.player] event in
            if case .fileLoaded = event { positionAtLoad = player.value(of: .playbackPosition) }
        }
        try await harness.player.execute(.load, LoadRequest(url, paused: true, start: MediaTime(seconds: 1)))
        token.cancel()
        #expect(positionAtLoad == MediaTime(seconds: 1))
        #expect(await harness.wait { harness.session.state == .ready && harness.renders == 1 })
        let firsts = harness.runtime.renders.firstPTSByGeneration.withLock { $0 }
        #expect(firsts == [2: 1_000_000_000])
        #expect(!harness.events.contains { if case .seek = $0 { true } else { false } })

        // Clamped to the media.
        try await harness.player.execute(.load, LoadRequest(url, paused: true, start: MediaTime(seconds: 9)))
        #expect(harness.position == 1.5)
        await harness.session.shutdown()
    }

    @Test func staleGenerationFramesNeverRender() async throws {
        let harness = Harness(media: MockMedia(duration: 3))
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .playing && harness.renders > 2 })
        // Scrub rapidly: every seek bumps the generation while older frames are still queued.
        for step in 0..<20 {
            try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: Double(step % 5) * 0.4), mode: .keyframe))
            try await Task.sleep(for: .milliseconds(3))
        }
        #expect(await harness.wait { harness.session.state == .playing })
        #expect(harness.runtime.renders.generationRegressions.load(ordering: .relaxed) == 0)
        #expect(harness.runtime.renders.lastGeneration.load(ordering: .relaxed) == 21)
        await harness.session.shutdown()
    }

    @Test func videoOnlyRunsOnHostTime() async throws {
        let harness = Harness(media: MockMedia(duration: 0.5, hasAudio: false))
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(harness.session.activeComponents.audioOutput == nil)
        #expect(harness.runtime.renders.lastPTS.load(ordering: .relaxed) == MediaTime(value: 14, timescale: 30).nanoseconds)
        await harness.session.shutdown()
    }

    @Test func audioOnlyWithoutPresenter() async throws {
        let harness = Harness(media: MockMedia(duration: 0.5), withDisplay: false)
        try await harness.start()
        #expect(harness.session.activeComponents.videoDecoder == nil)
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(harness.position >= 0.45)
        await harness.session.shutdown()
    }

    @Test func rateVolumeAndMuteReachTheOutput() async throws {
        let harness = Harness(media: MockMedia(duration: 3), hostClock: ManualHostClock())
        try await harness.start()
        #expect(await harness.playAudio { harness.session.state == .playing && harness.position > 0.1 })
        let output = try #require(harness.outputs.last)

        // The mock decoder writes ±0.25; the core applies the gain before the output.
        try harness.player.set(.audioVolume, to: 50)
        #expect(await harness.playAudio { output.peak == 0.125 })
        try harness.player.set(.audioMute, to: true)
        #expect(await harness.playAudio { output.peak == 0 })

        try harness.player.set(.playbackRate, to: 2)
        #expect(output.rate.withLock { $0 } == 2)
        // Media time against the session's host clock, not the length of a sleep: the audio-driven clock runs at 2x.
        let hostClock = harness.session.hostClock
        let startHost = hostClock.now()
        let start = harness.session.position.seconds
        #expect(await harness.playAudio { harness.session.position.seconds - start >= 0.8 })
        let elapsed = Double(hostClock.now().nanoseconds(since: startHost)) / 1e9
        let speed = (harness.session.position.seconds - start) / elapsed
        #expect(speed > 1.8 && speed < 2.2, "Expected media at 2x host time, got \(speed)x")
        await harness.session.shutdown()
    }

    /// docs/architecture/audio.md#loudness-normalization: the mock's ±0.25 at Nyquist measures about −5.7 LUFS, so normalizing cuts it
    /// about 12 dB; after turning it off, a seek's first audio is at full level again.
    @Test func normalizeLowersLoudAudio() async throws {
        let harness = Harness(media: MockMedia(duration: 3))
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .playing && harness.position > 0.1 })
        let output = try #require(harness.outputs.last)
        #expect(output.peak == 0.25)

        try harness.player.set(.audioNormalize, to: true)
        #expect(await harness.wait { output.peak > 0 && output.peak < 0.07 })

        try harness.player.set(.audioNormalize, to: false)
        try await harness.player.execute(.seek, SeekRequest(to: .zero))
        #expect(await harness.wait { harness.session.state == .playing && output.peak == 0.25 })
        await harness.session.shutdown()
    }

    /// docs/architecture/engine.md#clock-and-av-sync: resuming re-anchors on the output's timestamps without a jump,
    /// although the device's sample time kept running while paused, and even if the output's host time lags by the
    /// pause (`AVAudioEngine.pause()`). On a virtual clock: in real time, a late start of the device reads as a jump.
    @Test(arguments: [false, true])
    func resumeContinuesFromThePausedPosition(staleAudioHostTime: Bool) async throws {
        let hostClock = ManualHostClock()
        let harness = Harness(media: MockMedia(duration: 3), staleAudioHostTime: staleAudioHostTime, hostClock: hostClock)
        try await harness.start()
        #expect(await harness.playAudio { harness.session.state == .playing && harness.session.position.seconds > 0.3 })
        let output = try #require(harness.outputs.last)
        try await harness.player.execute(.pause)
        let pausedAt = harness.session.position.seconds
        try #require(await harness.wait { output.nextPull == nil })
        hostClock.advance(milliseconds: 300)
        let pulled = output.audiblePulls.load(ordering: .relaxed)

        try await harness.player.execute(.play)
        #expect(await harness.playAudio { harness.session.position.seconds > pausedAt + 0.2 })
        let played = Double(Int64(output.audiblePulls.load(ordering: .relaxed) - pulled) * MockAudioOutput.period) / 1e9
        let jump = harness.session.position.seconds - pausedAt - played
        #expect(abs(jump) < 0.05, "Position jumped \(jump) s on resume")
        await harness.session.shutdown()
    }

    @Test func rotationRecompilesThePlan() async throws {
        let harness = Harness()
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.renders == 1 })
        #expect(harness.player.value(of: .videoDisplaySize) == PixelSize(width: 64, height: 36))
        try harness.player.set(.videoRotate, to: 90)
        #expect(harness.session.displayPlan?.geometry.rotation == .clockwise90)
        #expect(harness.player.value(of: .videoDisplaySize) == PixelSize(width: 36, height: 64))
        // Redraw while paused, then idle again.
        #expect(await harness.wait { harness.renders == 2 })
        try await harness.player.execute(.stop)
        #expect(harness.player.value(of: .videoDisplaySize) == nil)
        await harness.session.shutdown()
    }

    /// Adjustments while the runtime prepares the adjusted plan start no more preparations; the plan built after it has
    /// the last value, and no superseded plan is built or applied (docs/architecture/rendering.md#compilation).
    @Test func adjustmentsDuringPreparationBuildTheLastValue() async throws {
        let gate = MockAsyncGate()
        let runtime = MockDisplayRuntime(requiresPreparation: { Self.adjustment(in: $0) != nil }, preparationGate: gate)
        let harness = Harness(runtime: runtime)
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.renders == 1 })
        let plan = harness.session.displayPlan
        for value in 1...10 {
            try harness.player.set(.videoBrightness, to: value)
        }
        #expect(await harness.wait { runtime.preparations.withLock { $0.count } == 1 })
        #expect(harness.session.displayPlan == plan)

        gate.open()
        #expect(await harness.wait { Self.adjustment(in: harness.session.displayPlan)?.brightness == 0.1 })
        #expect(runtime.preparations.withLock { $0.count } == 2, "The first value's, then the last one's")
        #expect(runtime.plans.withLock { $0.count { Self.adjustment(in: $0) != nil } } == 1)
        #expect(harness.presenters.last?.appliedOutputs.withLock { $0.count } == 2)
        await harness.session.shutdown()
    }

    /// Stopping while the runtime prepares a plan: the plan is never built, and the connection releases what drawing
    /// held after the pipelines, as on any stop.
    @Test func stopDuringPreparationBuildsNothing() async throws {
        let gate = MockAsyncGate()
        let runtime = MockDisplayRuntime(requiresPreparation: { Self.adjustment(in: $0) != nil }, preparationGate: gate)
        let harness = Harness(runtime: runtime)
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.renders == 1 })
        try harness.player.set(.videoBrightness, to: 10)
        #expect(await harness.wait { runtime.preparations.withLock { $0.count } == 1 })
        try await harness.player.execute(.stop)
        let released = MockDisplayRuntime.IdleRelease(onMainThread: true, livePipelines: 0)
        #expect(runtime.idleReleases.withLock { $0 } == [released])

        gate.open()
        #expect(await harness.wait { runtime.prepared.withLock { $0.count } == 1 })
        // Time for the binding's task to resume on the main actor, had it not been cancelled.
        try await Task.sleep(for: .milliseconds(50))
        #expect(runtime.plans.withLock { $0.count } == 1)
        #expect(runtime.idleReleases.withLock { $0 } == [released])
        await harness.session.shutdown()
    }

    /// VID-09: each adjustment recompiles the plan; neutral values compile the unadjusted plan again.
    @Test func colorAdjustmentsRecompileThePlan() async throws {
        let harness = Harness()
        try harness.player.set(.videoGamma, to: 20)
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.renders == 1 })
        #expect(Self.adjustment(in: harness.session.displayPlan)?.gamma == pow(8, 0.2), "Applied at load")
        try harness.player.set(.videoBrightness, to: 10)
        try harness.player.set(.videoContrast, to: -10)
        try harness.player.set(.videoSaturation, to: 300)
        let adjustment = try #require(Self.adjustment(in: harness.session.displayPlan))
        #expect(adjustment.brightness == 0.1)
        #expect(adjustment.contrast == 0.9)
        #expect(adjustment.saturation == 2, "Clamped to 100")
        // Redraw while paused.
        #expect(await harness.wait { harness.renders == 2 })
        for key in [PropertyKey<Int>.videoBrightness, .videoContrast, .videoSaturation, .videoGamma] {
            try harness.player.set(key, to: 0)
        }
        #expect(harness.session.displayPlan?.passes.count == 1)
        #expect(Self.adjustment(in: harness.session.displayPlan) == nil)
        await harness.session.shutdown()
    }

    nonisolated static func adjustment(in plan: DisplayPlan?) -> DisplayStep.ColorAdjust? {
        guard case .fused(let pass) = plan?.passes.first, case .source(let steps) = pass.fetch else { return nil }
        return steps.colorAdjust
    }

    /// From the track, so known at `fileLoaded` even before the presenter has a size (no display plan yet).
    @Test func displaySizeDoesNotWaitForTheDisplay() async throws {
        let harness = Harness()
        var sizeAtLoad: PixelSize??
        let token = harness.player.onEvent { event in
            if case .fileLoaded = event { sizeAtLoad = harness.player.value(of: .videoDisplaySize) }
        }
        try await harness.session.attach(PresentationSurface(NSObject()))
        // Before the first layout.
        harness.presenters.last?.updateTarget { $0.size = .zero }
        try await harness.player.execute(.load, LoadRequest(#require(URL(string: "mock://clip"))))
        token.cancel()
        #expect(harness.session.displayPlan == nil)
        #expect(sizeAtLoad == PixelSize(width: 64, height: 36))
        await harness.session.shutdown()
    }

    @Test func targetChangeDuringLoadReachesThePlan() async throws {
        // The target changes inside `makePipeline`, before the session holds the pipeline.
        let size = PixelSize(width: 1280, height: 720)
        let harness = Harness(
            videoDecoders: [MockVideoDecoderFactory(id: "mock-hw", outputFormat: .p010)],
            runtime: MockDisplayRuntime(resizesTarget: size)
        )
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.session.displayPlan?.output.size == size })
        // The plan, not the presenter, picks the 10-bit drawable.
        #expect(harness.session.displayPlan?.source.pixelFormat == .p010)
        #expect(harness.session.displayPlan?.output.pixelFormat == .bgr10a2Unorm)
        await harness.session.shutdown()
    }

    /// ADR 18: the plan decides the drawable format and color; the presenter applies each new plan once, after its
    /// pipeline is built.
    @Test func presenterAppliesEachNewPlan() async throws {
        let harness = Harness()
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.renders == 1 })
        let presenter = try #require(harness.presenters.last)
        let plan = try #require(harness.session.displayPlan)
        #expect(presenter.appliedOutputs.withLock { $0 } == [plan.output])

        // Same plan: nothing to apply.
        presenter.updateTarget { $0.refreshRateRange = 24...120 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(presenter.appliedOutputs.withLock { $0.count } == 1)

        let size = PixelSize(width: 1280, height: 720)
        presenter.updateTarget { $0.size = size }
        #expect(await harness.wait { presenter.appliedOutputs.withLock { $0.count } == 2 })
        #expect(presenter.appliedOutputs.withLock { $0.last?.size } == size)
        await harness.session.shutdown()
    }

    @Test func refreshRateChangeOnlyUpdatesTheFrameRateRange() async throws {
        let harness = Harness()
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.renders == 1 && harness.restarts == 1 })
        let presenter = try #require(harness.presenters.last)
        // The Render thread hands over the range after the restart (`DisplayBinding.setRestarting`).
        #expect(await harness.wait { presenter.frameRateRange.withLock { $0 } == FrameRateRange(minimum: 30, maximum: 120, preferred: 30) })
        let requests = presenter.frameRateRequests.load(ordering: .relaxed)
        let pipelines = harness.runtime.plans.withLock { $0.count }

        // Moved to a 60 Hz screen: 30p still divides it, under a new top rate.
        presenter.updateTarget { $0.refreshRateRange = 60...60 }
        #expect(await harness.wait { presenter.frameRateRequests.load(ordering: .relaxed) == requests + 1 })
        #expect(presenter.frameRateRange.withLock { $0 } == FrameRateRange(minimum: 30, maximum: 60, preferred: 30))
        #expect(harness.runtime.plans.withLock { $0.count } == pipelines)

        // A ProMotion screen with the same top rate leaves the range as it is; neither it nor a size change, which
        // recompiles, sets the range again.
        presenter.updateTarget { $0.refreshRateRange = 24...60 }
        presenter.updateTarget { $0.size = PixelSize(width: 1280, height: 720) }
        #expect(await harness.wait { harness.runtime.plans.withLock { $0.count } == pipelines + 1 })
        #expect(presenter.frameRateRequests.load(ordering: .relaxed) == requests + 1)
        await harness.session.shutdown()
    }

    /// The range follows the played frame rate: 30p at 2x divides the mock's 120 Hz, at 1.5x (45 fps) it does not, nor at
    /// 1.25x (37.5 fps), which therefore sets no range.
    @Test func rateChangeUpdatesTheFrameRateRange() async throws {
        let harness = Harness()
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.renders == 1 && harness.restarts == 1 })
        let presenter = try #require(harness.presenters.last)
        // The Render thread hands over the range after the restart (`DisplayBinding.setRestarting`).
        #expect(await harness.wait { presenter.frameRateRange.withLock { $0 } == FrameRateRange(minimum: 30, maximum: 120, preferred: 30) })

        try harness.player.set(.playbackRate, to: 2)
        #expect(await harness.wait { presenter.frameRateRange.withLock { $0 } == FrameRateRange(minimum: 60, maximum: 120, preferred: 60) })
        try harness.player.set(.playbackRate, to: 1.5)
        #expect(await harness.wait { presenter.frameRateRange.withLock { $0 } == FrameRateRange(minimum: 120, maximum: 120, preferred: 120) })
        let requests = presenter.frameRateRequests.load(ordering: .relaxed)
        try harness.player.set(.playbackRate, to: 1.25)
        try harness.player.set(.playbackRate, to: 2)
        #expect(await harness.wait { presenter.frameRateRange.withLock { $0 } == FrameRateRange(minimum: 60, maximum: 120, preferred: 60) })
        #expect(presenter.frameRateRequests.load(ordering: .relaxed) == requests + 1)
        await harness.session.shutdown()
    }

    /// `video.sync` paces the display: at 0.999x (29.97 fps on 120 Hz) `display-resample` asks for a divisor of the
    /// refresh rate, 30 Hz, and `audio` for the played rate; a display bound again keeps it.
    @Test func videoSyncChangesThePacing() async throws {
        let harness = Harness()
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.renders == 1 })
        let presenter = try #require(harness.presenters.last)
        try harness.player.set(.playbackRate, to: 0.999)
        #expect(await harness.wait { presenter.frameRateRange.withLock { $0 } == FrameRateRange(minimum: 30, maximum: 120, preferred: 30) })
        try harness.player.set(.videoSync, to: .audio)
        let played = 30 * 0.999
        #expect(await harness.wait {
            presenter.frameRateRange.withLock { $0 } == FrameRateRange(minimum: played, maximum: 120, preferred: played)
        })
        await harness.session.shutdown()
    }

    /// A load paces the display for `playback.rate` and `video.sync` from its restart: the full range until then, and one
    /// range after, not one for rate 1 and `audio` first (which would restart a display link at a new interval).
    @Test(arguments: [(2.0, VideoSync.displayResample, 60.0), (0.999, .audio, 30 * 0.999)])
    func aLoadSetsTheFrameRateRangeOnce(rate: Double, sync: VideoSync, preferred: Double) async throws {
        let harness = Harness()
        try harness.player.set(.playbackRate, to: rate)
        try harness.player.set(.videoSync, to: sync)
        try await harness.start(paused: true)
        let presenter = try #require(harness.presenters.last)
        let paced = FrameRateRange(minimum: preferred, maximum: 120, preferred: preferred)
        #expect(await harness.wait { harness.restarts == 1 && presenter.frameRateRange.withLock { $0 } == paced })
        #expect(presenter.frameRateRanges.withLock { $0 } == [FrameRateRange(minimum: 120, maximum: 120, preferred: 120), paced])
        await harness.session.shutdown()
    }

    /// Until a load or seek restarts playback, the display runs at its top rate, so the first frame waits less for a
    /// vsync (PERF-02); then at the pacing's rate.
    @Test func restartsAtTheTopRefreshRate() async throws {
        let harness = Harness()
        try await harness.start(paused: true)
        let presenter = try #require(harness.presenters.last)
        let top = FrameRateRange(minimum: 120, maximum: 120, preferred: 120)
        let paced = FrameRateRange(minimum: 30, maximum: 120, preferred: 30)
        #expect(await harness.wait { harness.restarts == 1 && presenter.frameRateRange.withLock { $0 } == paced })

        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 0.5), mode: .exact))
        #expect(await harness.wait { harness.restarts == 2 && presenter.frameRateRange.withLock { $0 } == paced })
        #expect(presenter.frameRateRanges.withLock { $0 } == [top, paced, top, paced])
        await harness.session.shutdown()
    }

    // MARK: Presenter and runtime pairing

    /// The first presenter has no compatible runtime: attach falls back to the next factory instead of failing at load.
    @Test func attachPairsTheFirstCompatiblePresenter() async throws {
        let harness = Harness(withDisplay: false)
        let foreign = MockPresenterFactory(id: "foreign")
        let runtime = MockDisplayRuntime(presenterIDs: ["mock-presenter"])
        let display = RegistrationOwner(id: "display")
        harness.store.add(display)
        let registrar = harness.store.makeRegistrar(owner: display)
        try registrar.register(foreign)
        try registrar.register(harness.presenters)
        try registrar.register(runtime)

        try await harness.start()
        #expect(await harness.wait { harness.session.state == .playing && runtime.renders.count.load(ordering: .relaxed) > 0 })
        #expect(foreign.presenters.withLock { $0.count } == 1, "Made, then declined")
        #expect(harness.session.activeComponents.presenter == "mock-presenter")
        #expect(harness.session.activeComponents.displayRuntime == "mock-runtime")
        #expect(runtime.connections.load(ordering: .relaxed) == 1)
        await harness.session.shutdown()
    }

    /// docs/architecture/rendering.md#runtime-interface: a runtime without a step the plan needs fails the load with why.
    @Test func loadFailsWithoutARequiredStep() async {
        let runtime = MockDisplayRuntime(supportedSteps: Set(DisplayStep.Kind.allCases).subtracting([.scale]))
        let harness = Harness(media: MockMedia(duration: 1), runtime: runtime)
        await #expect(throws: PlayerError(.displayFailed, detail: "the display runtime has no scale step")) {
            try await harness.start()
        }
        #expect(harness.renders == 0)
        await harness.session.shutdown()
    }

    /// The steps do not depend on the size: a load before the first layout fails as well, not once the size arrives.
    @Test func loadFailsWithoutARequiredStepBeforeTheTargetHasASize() async throws {
        let runtime = MockDisplayRuntime(supportedSteps: Set(DisplayStep.Kind.allCases).subtracting([.scale]))
        let harness = Harness(media: MockMedia(duration: 1), runtime: runtime)
        try await harness.session.attach(PresentationSurface(NSObject()))
        let presenter = try #require(harness.presenters.last)
        presenter.updateTarget { $0.size = PixelSize(width: 0, height: 0) }
        await #expect(throws: PlayerError(.displayFailed, detail: "the display runtime has no scale step")) {
            try await harness.player.execute(.load, LoadRequest(#require(URL(string: "mock://clip"))))
        }
        presenter.updateTarget { $0.size = PixelSize(width: 640, height: 360) }
        #expect(harness.renders == 0)
        await harness.session.shutdown()
    }

    @Test func attachFailsWithoutACompatibleRuntime() async throws {
        let harness = Harness(withDisplay: false)
        let display = RegistrationOwner(id: "display")
        harness.store.add(display)
        let registrar = harness.store.makeRegistrar(owner: display)
        try registrar.register(harness.presenters)
        try registrar.register(MockDisplayRuntime(presenterIDs: []))

        await #expect(throws: PlayerError(.displayFailed, detail: "presenter: mock-presenter: display runtime: mock-runtime: mock-presenter is not listed")) {
            try await harness.session.attach(PresentationSurface(NSObject()))
        }
        await harness.session.shutdown()
    }

    /// The paired runtime's module was disabled: the presenter pairs with another runtime, which the next load keeps.
    @Test func loadPairsAgainWhenTheRuntimeIsGone() async throws {
        let harness = Harness(withDisplay: false)
        let first = MockDisplayRuntime(id: "first")
        let second = MockDisplayRuntime(id: "second")
        let firstOwner = RegistrationOwner(id: "first")
        harness.store.add(firstOwner)
        try harness.store.makeRegistrar(owner: firstOwner).register(first)
        let display = RegistrationOwner(id: "display")
        harness.store.add(display)
        let registrar = harness.store.makeRegistrar(owner: display)
        try registrar.register(harness.presenters)
        try registrar.register(second)

        try await harness.start()
        #expect(await harness.wait { harness.session.state == .playing && first.renders.count.load(ordering: .relaxed) > 0 })
        #expect(harness.session.activeComponents.displayRuntime == "first")

        harness.store.removeAll(ownedBy: firstOwner)
        try await harness.player.execute(.load, LoadRequest(#require(URL(string: "mock://clip"))))
        #expect(await harness.wait { harness.session.state == .playing && second.renders.count.load(ordering: .relaxed) > 0 })
        #expect(harness.session.activeComponents.displayRuntime == "second")
        #expect(harness.presenters.presenters.withLock { $0.count } == 1, "Same presenter")
        await harness.session.shutdown()
        #expect(first.releasesOnMainThread.withLock { $0 } == [true])
    }

    /// The presenter's module was disabled: a presenter is made from the kept surface with another factory, which the
    /// next load keeps.
    @Test func loadMakesAPresenterAgainWhenItsFactoryIsGone() async throws {
        let harness = Harness(withDisplay: false)
        let firstOwner = RegistrationOwner(id: "first")
        harness.store.add(firstOwner)
        try harness.store.makeRegistrar(owner: firstOwner).register(harness.presenters)
        let second = MockPresenterFactory(id: "second")
        let display = RegistrationOwner(id: "display")
        harness.store.add(display)
        let registrar = harness.store.makeRegistrar(owner: display)
        try registrar.register(second)
        try registrar.register(harness.runtime)

        try await harness.start()
        #expect(await harness.wait { harness.session.state == .playing && harness.renders > 0 })
        #expect(harness.session.activeComponents.presenter == "mock-presenter")

        harness.store.removeAll(ownedBy: firstOwner)
        try await harness.player.execute(.load, LoadRequest(#require(URL(string: "mock://clip"))))
        #expect(await harness.wait { harness.session.state == .playing && second.last?.active.load(ordering: .acquiring) == true })
        #expect(harness.session.activeComponents.presenter == "second")
        #expect(harness.runtime.connections.load(ordering: .relaxed) == 2)
        await harness.session.shutdown()
        #expect(harness.runtime.releasesOnMainThread.withLock { $0 } == [true, true])
    }

    /// Pipelines hold their connection and are released on the Render thread; the connection, whose `deinit` may wait
    /// for the GPU, must still be released last, on the main actor (docs/architecture/engine.md#core-protocols).
    @Test func connectionsAreReleasedOnTheMainActorAfterTheirPipelines() async throws {
        let harness = Harness()
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .playing && harness.renders > 0 })
        // A recompile replaces the pipeline on the Render thread.
        let presenter = try #require(harness.presenters.last)
        presenter.updateTarget { $0.size = PixelSize(width: 1280, height: 720) }
        #expect(await harness.wait { harness.runtime.plans.withLock { $0.count } == 2 })

        // A new surface while the media plays: the old pairing stays with the binding until unload.
        try await harness.session.attach(PresentationSurface(NSObject()))
        #expect(harness.runtime.releasesOnMainThread.withLock { $0 }.isEmpty)
        try await harness.player.execute(.stop)
        #expect(harness.runtime.releasesOnMainThread.withLock { $0 } == [true])

        try await harness.player.execute(.load, LoadRequest(#require(URL(string: "mock://clip"))))
        #expect(await harness.wait { harness.session.state == .playing && harness.presenters.last?.active.load(ordering: .acquiring) == true })
        await harness.session.shutdown()
        #expect(harness.runtime.releasesOnMainThread.withLock { $0 } == [true, true])
    }

    /// A recompile keeps the binding; each unload of the last binding releases what drawing held, once, on the main
    /// actor after the pipelines (docs/architecture/rendering.md#runtime-interface).
    @Test func unloadReleasesTheConnectionsIdleResources() async throws {
        let harness = Harness()
        let released = MockDisplayRuntime.IdleRelease(onMainThread: true, livePipelines: 0)
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .playing && harness.renders > 0 })
        let presenter = try #require(harness.presenters.last)
        presenter.updateTarget { $0.size = PixelSize(width: 1280, height: 720) }
        #expect(await harness.wait { harness.runtime.plans.withLock { $0.count } == 2 })
        #expect(harness.runtime.idleReleases.withLock { $0 }.isEmpty)

        // A replacing load unloads the first media.
        try await harness.player.execute(.load, LoadRequest(#require(URL(string: "mock://clip"))))
        #expect(await harness.wait { harness.session.state == .playing })
        #expect(harness.runtime.idleReleases.withLock { $0 } == [released])
        try await harness.player.execute(.stop)
        try await harness.player.execute(.stop)
        #expect(harness.runtime.idleReleases.withLock { $0 } == [released, released])
        await harness.session.shutdown()
        #expect(harness.runtime.idleReleases.withLock { $0 } == [released, released])
    }
}

private struct FileSchemeFactory: MediaSourceFactory {
    var id: String { "file-scheme" }
    var schemes: Set<String> { ["file", "smb", "mock"] }
    func open(_ url: URL) throws -> any MediaSource { throw MockError(description: "not opened") }
}

/// Makes `MockDemuxer`s that read their source before every packet, so a `StallingSource` stalls the Demux thread rather
/// than `make`.
/// Every `make` throws `error`.
private struct FailingDemuxerFactory: DemuxerFactory {
    let error: MockError
    var id: String { "failing-demuxer" }
    func probe(_ source: any MediaSource) -> ProbeScore { .certain }
    func make(_ source: any MediaSource, opener: any MediaOpener) throws -> any Demuxer { throw error }
}

private final class PacketReadingDemuxerFactory: DemuxerFactory {
    /// Reads that threw.
    let failedReads = Atomic<Int>(0)
    var id: String { "packet-reading-demuxer" }

    func probe(_ source: any MediaSource) -> ProbeScore { .certain }

    func make(_ source: any MediaSource, opener: any MediaOpener) throws -> any Demuxer {
        PacketReadingDemuxer(source: source, factory: self)
    }
}

private final class PacketReadingDemuxer: Demuxer {
    private let base = MockDemuxer(media: MockMedia())
    private let source: any MediaSource
    private let factory: PacketReadingDemuxerFactory

    init(source: any MediaSource, factory: PacketReadingDemuxerFactory) {
        self.source = source
        self.factory = factory
    }

    var tracks: [Track] { base.tracks }

    func setEnabledTracks(_ indices: Set<Int>) {
        base.setEnabledTracks(indices)
    }

    func readPacket() throws -> Packet? {
        var byte: UInt8 = 0
        do {
            _ = try withUnsafeMutableBytes(of: &byte) { try source.read(into: $0, at: 0) }
        } catch {
            factory.failedReads.add(1, ordering: .releasing)
            throw error
        }
        return try base.readPacket()
    }

    func seek(to time: MediaTime, mode: SeekMode) throws {
        try base.seek(to: time, mode: mode)
    }
}
