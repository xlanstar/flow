import FlowComponents
import FlowController
@_spi(Testing) import FlowEngine
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import Synchronization
import Testing

/// docs/architecture/modules.md#enabling-and-disabling: registrations, revocations, and preference changes reach the media playing at
/// once, each kind through its path, with mock modules.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ReselectionTests {
    static let subtitle = MockSubtitleTrack(cues: [MockSubtitleTrack.Cue(start: 0, duration: 30, text: "A")])

    /// Registers what `register` adds under a new owner at `position`, as a module's activation does.
    @discardableResult
    func add(
        _ harness: Harness,
        _ id: String,
        at position: ComponentStore.Position = .first,
        _ register: (ComponentRegistrar) throws -> Void
    ) throws -> RegistrationOwner {
        let owner = RegistrationOwner(id: id)
        harness.store.add(owner, at: position)
        try register(harness.store.makeRegistrar(owner: owner))
        return owner
    }

    func live(_ factory: MockVideoDecoderFactory) -> Int { factory.counters.live.load(ordering: .relaxed) }
    func generations(_ harness: Harness) -> Int { harness.runtime.renders.firstPTSByGeneration.withLock(\.count) }

    /// The video decoder fallback path, without a failure: revoked, the next decoder takes over; registered again, the
    /// preferred one comes back. Not a seek: no event, and playback goes on.
    @Test func videoDecoderFollowsItsModule() async throws {
        let harness = Harness(media: MockMedia(duration: 20))
        let preferred = MockVideoDecoderFactory(id: "preferred")
        let owner = try add(harness, "preferred") { try $0.register(preferred) }
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .playing && harness.renders > 0 })
        #expect(harness.session.activeComponents.videoDecoder == "preferred")

        harness.store.removeAll(ownedBy: owner)
        #expect(await harness.wait { harness.session.activeComponents.videoDecoder == "mock-hw" })
        #expect(await harness.wait { live(preferred) == 0 }, "The revoked module's decoder is released")
        let fallback = harness.videoDecoders[0]
        #expect(await harness.wait { fallback.counters.packets.load(ordering: .relaxed) > 5 && harness.session.state == .playing })

        try harness.store.makeRegistrar(owner: owner).register(preferred)
        #expect(await harness.wait { harness.session.activeComponents.videoDecoder == "preferred" })
        #expect(await harness.wait { live(fallback) == 0 })
        #expect(await harness.wait { preferred.counters.packets.load(ordering: .relaxed) > 5 })
        #expect(harness.runtime.renders.generationRegressions.load(ordering: .relaxed) == 0)
        #expect(!harness.events.contains { if case .seek = $0 { true } else { false } })
        #expect(harness.session.state == .playing)
        await harness.session.shutdown()
    }

    /// A change that would choose the same components replaces nothing.
    @Test func lessPreferredRegistrationKeepsTheMedia() async throws {
        let harness = Harness(media: MockMedia(duration: 5))
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.session.state == .ready && harness.renders > 0 })
        let before = generations(harness)
        try add(harness, "later", at: .last) { registrar in
            try registrar.register(MockVideoDecoderFactory(id: "later-video"))
            try registrar.register(MockAudioDecoderFactory(id: "later-audio"))
            try registrar.register(MockAudioOutputFactory(id: "later-output"))
            try registrar.register(MockPresenterFactory(id: "later-presenter"))
            try registrar.register(MockDisplayRuntime(id: "later-runtime"))
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(harness.session.activeComponents.videoDecoder == "mock-hw")
        #expect(harness.session.activeComponents.audioOutput == "mock-audio-output")
        #expect(harness.session.activeComponents.displayRuntime == "mock-runtime")
        #expect(generations(harness) == before)
        #expect(harness.outputs.outputs.withLock(\.count) == 1)
        #expect(harness.presenters.presenters.withLock(\.count) == 1)
        await harness.session.shutdown()
    }

    /// The audio output format change path: a new output, ring, and decoder; then the decoder alone.
    @Test func audioFollowsItsModules() async throws {
        let harness = Harness(media: MockMedia(duration: 20))
        let output = MockAudioOutputFactory(id: "preferred-output")
        let outputOwner = try add(harness, "output") { try $0.register(output) }
        let decoder = MockAudioDecoderFactory(id: "preferred-audio")
        let decoderOwner = try add(harness, "decoder") { try $0.register(decoder) }
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .playing && harness.position > 0.2 })
        #expect(harness.session.activeComponents.audioOutput == "preferred-output")
        #expect(harness.session.activeComponents.audioDecoder == "preferred-audio")

        harness.store.removeAll(ownedBy: outputOwner)
        #expect(await harness.wait { harness.session.activeComponents.audioOutput == "mock-audio-output" })
        let pulls = { harness.outputs.last?.pulls.load(ordering: .relaxed) ?? 0 }
        #expect(await harness.wait { pulls() > 10 }, "The new output plays")
        #expect(harness.session.activeComponents.audioDecoder == "preferred-audio")

        harness.store.removeAll(ownedBy: decoderOwner)
        #expect(await harness.wait { harness.session.activeComponents.audioDecoder == "mock-audio-decoder" })
        #expect(await harness.wait { decoder.counters.live.load(ordering: .relaxed) == 0 })
        #expect(harness.outputs.outputs.withLock(\.count) == 1, "Only the decoder is replaced")
        let before = pulls()
        #expect(await harness.wait { pulls() > before + 10 && harness.session.state == .playing })
        await harness.session.shutdown()
    }

    /// docs/codecs.md#playback-rules: when no output remaining opens, audio stops and video plays on.
    @Test func lastAudioOutputGoneDropsAudio() async throws {
        let harness = Harness(media: MockMedia(duration: 20), audioOutputFails: true)
        let owner = try add(harness, "output") { try $0.register(MockAudioOutputFactory(id: "only-output")) }
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .playing && harness.position > 0.2 })

        harness.store.removeAll(ownedBy: owner)
        #expect(await harness.wait { harness.session.activeComponents.audioDecoder == nil })
        let renders = harness.renders
        #expect(await harness.wait { harness.renders > renders + 10 && harness.session.state == .playing })
        await harness.session.shutdown()
    }

    /// The subtitle track switch path: the track plays again with the renderer chosen now; without one, subtitles go off.
    @Test func subtitlesFollowTheirModules() async throws {
        let harness = Harness(media: MockMedia(duration: 20, subtitles: [Self.subtitle]), subtitleRenderers: [])
        let first = MockSubtitleRendererFactory(id: "first-renderer")
        let firstOwner = try add(harness, "first") { try $0.register(first) }
        let second = MockSubtitleRendererFactory(id: "second-renderer")
        let secondOwner = try add(harness, "second", at: .last) { try $0.register(second) }
        try await harness.start()
        #expect(await harness.wait { harness.session.activeComponents.subtitleRenderer == "first-renderer" })
        #expect(await harness.wait { harness.runtime.renders.snapshot.last?.overlay != nil })

        harness.store.removeAll(ownedBy: firstOwner)
        #expect(await harness.wait { harness.session.activeComponents.subtitleRenderer == "second-renderer" })
        #expect(await harness.wait { harness.runtime.renders.snapshot.last.map { second.log.text(of: $0.overlay) == "A" } == true })
        #expect(harness.player.value(of: .subTrack) == 1)
        #expect(!harness.events.contains(.trackSwitched), "The same track plays")

        harness.store.removeAll(ownedBy: secondOwner)
        #expect(await harness.wait { harness.events.contains(.trackSwitched) })
        #expect(harness.player.value(of: .subTrack) == nil)
        #expect(harness.session.activeComponents.subtitleRenderer == nil)
        #expect(await harness.wait { harness.runtime.renders.snapshot.last?.overlay == nil })
        #expect(harness.session.state == .playing)
        await harness.session.shutdown()
    }

    /// docs/architecture/rendering.md#hook-points: nodes registered while media plays run from the next pipeline, without
    /// loading again; unregistered, they leave it.
    @Test func displayNodesFollowTheirModule() async throws {
        let harness = Harness(media: MockMedia(duration: 20))
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .playing && harness.renders > 0 })
        let node = MockShaderNode("invert")
        let owner = try add(harness, "shaders", at: .last) { try $0.register(node) }
        #expect(await harness.wait { harness.runtime.nodes.withLock { $0.last } == ["invert"] })

        try harness.store.makeRegistrar(owner: owner).unregister(node)
        #expect(await harness.wait { harness.runtime.nodes.withLock { $0.last } == [] })
        #expect(harness.session.state == .playing)
        #expect(harness.events.count { if case .fileLoaded = $0 { true } else { false } } == 1, "Not loaded again")
        await harness.session.shutdown()
    }

    /// The re-pairing path: the presenter's module gone, a presenter is made again from the kept surface.
    @Test func presenterIsMadeAgainFromTheSurface() async throws {
        // Outlasts the waits: at the end the new presenter's vsync stops before a busy main actor sees it run.
        let harness = Harness(media: MockMedia(duration: 20), withDisplay: false)
        let firstOwner = try add(harness, "first", at: .last) { try $0.register(harness.presenters) }
        let second = MockPresenterFactory(id: "second")
        try add(harness, "display", at: .last) { registrar in
            try registrar.register(second)
            try registrar.register(harness.runtime)
        }
        try await harness.start()
        try #require(await harness.wait { harness.session.state == .playing && harness.renders > 0 })
        #expect(harness.session.activeComponents.presenter == "mock-presenter")

        harness.store.removeAll(ownedBy: firstOwner)
        #expect(await harness.wait { harness.session.activeComponents.presenter == "second" })
        #expect(
            await harness.wait { second.last?.active.load(ordering: .acquiring) == true },
            "\(harness.session.state), \(String(describing: harness.player.value(of: .playbackError))), \(harness.events)"
        )
        #expect(harness.presenters.last?.active.load(ordering: .acquiring) == false, "The old presenter stops")
        let renders = harness.renders
        #expect(await harness.wait { harness.renders > renders + 5 && harness.session.state == .playing })
        #expect(harness.runtime.connections.load(ordering: .relaxed) == 2)
        #expect(await harness.wait { harness.runtime.releasesOnMainThread.withLock { $0 } == [true] })
        await harness.session.shutdown()
    }

    /// The re-pairing path: the runtime's module gone, the presenter pairs with another runtime; it accepts another
    /// layout only, so the video decoder is chosen again for it.
    @Test func presenterPairsAgainWithAnotherRuntime() async throws {
        let harness = Harness(
            videoDecoders: [
                MockVideoDecoderFactory(id: "nv12"),
                MockVideoDecoderFactory(id: "p010", support: .software, outputFormat: .p010),
            ],
            withDisplay: false
        )
        let first = MockDisplayRuntime(id: "first")
        let second = MockDisplayRuntime(id: "second", acceptedPixelFormats: [.p010])
        let firstOwner = try add(harness, "first", at: .last) { try $0.register(first) }
        try add(harness, "display", at: .last) { registrar in
            try registrar.register(harness.presenters)
            try registrar.register(second)
        }
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.session.state == .ready && first.renders.count.load(ordering: .relaxed) > 0 })
        #expect(harness.session.activeComponents.videoDecoder == "nv12")

        harness.store.removeAll(ownedBy: firstOwner)
        #expect(await harness.wait { harness.session.activeComponents.displayRuntime == "second" })
        #expect(harness.session.activeComponents.videoDecoder == "p010")
        #expect(harness.session.displayPlan?.source.pixelFormat == .p010)
        // Paused, the new runtime still shows the frame at the position.
        #expect(await harness.wait { second.renders.snapshot.first?.pixelFormat == VideoPixelFormat.p010.cvPixelFormat(range: .limited) })
        #expect(harness.presenters.presenters.withLock(\.count) == 1, "Same presenter")
        #expect(await harness.wait { first.releasesOnMainThread.withLock { $0 } == [true] })
        #expect(harness.session.state == .ready)
        await harness.session.shutdown()
    }

    /// The re-pairing path with docs/architecture/rendering.md#runtime-interface: paired with a runtime without the
    /// `overlay` step, subtitles go off as without a renderer; paired again with one that has it, the track plays when
    /// chosen.
    @Test func subtitlesFollowTheRuntimeOverlayStep() async throws {
        let harness = Harness(media: MockMedia(duration: 20, subtitles: [Self.subtitle]), withDisplay: false)
        let first = MockDisplayRuntime(id: "first")
        let second = MockDisplayRuntime(id: "second", supportedSteps: Set(DisplayStep.Kind.allCases).subtracting([.overlay]))
        let firstOwner = try add(harness, "first", at: .last) { try $0.register(first) }
        try add(harness, "display", at: .last) { registrar in
            try registrar.register(harness.presenters)
            try registrar.register(second)
        }
        try await harness.start()
        #expect(await harness.wait { first.renders.snapshot.last?.overlay != nil })
        #expect(harness.session.activeComponents.subtitleRenderer == "mock-subtitle-renderer")

        harness.store.removeAll(ownedBy: firstOwner)
        #expect(await harness.wait { harness.session.activeComponents.displayRuntime == "second" })
        #expect(await harness.wait { harness.events.contains(.trackSwitched) })
        #expect(harness.player.value(of: .subTrack) == nil)
        #expect(harness.session.activeComponents.subtitleRenderer == nil)
        #expect(await harness.wait { harness.subtitleRenderers[0].log.live.load(ordering: .relaxed) == 0 })
        #expect(second.plans.withLock { !$0.isEmpty && !$0.contains { $0.passes.contains { $0.overlay != nil } } })

        try harness.store.makeRegistrar(owner: firstOwner).register(first)
        #expect(await harness.wait { harness.session.activeComponents.displayRuntime == "first" })
        try harness.player.set(.subTrack, to: 1)
        #expect(await harness.wait { harness.session.activeComponents.subtitleRenderer == "mock-subtitle-renderer" })
        #expect(await harness.wait { first.renders.snapshot.last.map { harness.subtitleRenderers[0].log.text(of: $0.overlay) == "A" } == true })
        #expect(harness.player.value(of: .subTrack) == 1)
        #expect(harness.session.state == .playing)
        await harness.session.shutdown()
    }

    /// Media sources and demuxers have no replacement path: the media opens again at the position, keeping `sub.track`,
    /// pause, and its properties; registered again, the preferred demuxer opens it again.
    @Test func demuxerReopensAtThePosition() async throws {
        let media = MockMedia(duration: 20, subtitles: [Self.subtitle, MockSubtitleTrack(isDefault: false, cues: [])])
        let harness = Harness(media: media)
        let preferred = MockDemuxerFactory(id: "preferred-demuxer", media: media)
        let owner = try add(harness, "preferred") { try $0.register(preferred) }
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .playing && harness.position > 0.3 })
        #expect(harness.session.activeComponents.demuxer == "preferred-demuxer")
        try harness.player.set(.subTrack, to: 2)
        try await harness.player.execute(.pause)
        #expect(await harness.wait { harness.events.contains(.trackSwitched) })
        let position = harness.player.value(of: .playbackPosition)
        let tracks = harness.player.value(of: .playbackTracks)
        let renders = harness.renders

        harness.store.removeAll(ownedBy: owner)
        #expect(await harness.wait { harness.session.activeComponents.demuxer == "mock-demuxer" && harness.session.state == .ready })
        #expect(harness.player.value(of: .playbackPosition) == position)
        #expect(harness.player.value(of: .playbackPaused))
        #expect(harness.player.value(of: .subTrack) == 2)
        #expect(harness.player.value(of: .playbackTracks) == tracks)
        #expect(harness.player.value(of: .playbackPath) == "mock://clip")
        // The first frame shown is the one at the position, as after an exact seek.
        let frame = MediaTime(seconds: 1.0 / Double(MockMedia.frameRate)).nanoseconds
        #expect(await harness.wait { harness.renders > renders })
        #expect(abs(harness.runtime.renders.lastPTS.load(ordering: .relaxed) - position.nanoseconds) <= frame)

        try harness.store.makeRegistrar(owner: owner).register(preferred)
        #expect(await harness.wait { harness.session.activeComponents.demuxer == "preferred-demuxer" && harness.session.state == .ready })
        #expect(harness.player.value(of: .playbackPosition) == position)
        try await harness.player.execute(.play)
        #expect(await harness.wait { harness.session.state == .playing && harness.position > position.seconds + 0.2 })
        await harness.session.shutdown()
    }

    /// A media source after the one in use cannot change the choice, so the media is not opened again; any demuxer may
    /// (probe scores rank first), so it is, and choosing the same, the media plays on.
    @Test func reopenOnlyWhenTheChoiceMayChange() async throws {
        let source = CountingSourceFactory()
        let harness = Harness(media: MockMedia(duration: 5), mediaSources: [source])
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.session.state == .ready && harness.renders > 0 })
        #expect(source.opens.load(ordering: .relaxed) == 1)

        try add(harness, "later-source", at: .last) { try $0.register(MockSourceFactory(id: "later-source")) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(source.opens.load(ordering: .relaxed) == 1)

        try add(harness, "later-demuxer", at: .last) { try $0.register(MockDemuxerFactory(id: "later-demuxer", media: MockMedia())) }
        #expect(await harness.wait { source.opens.load(ordering: .relaxed) == 2 })
        try await Task.sleep(for: .milliseconds(100))
        #expect(harness.events.count { if case .fileLoaded = $0 { true } else { false } } == 1)
        #expect(harness.session.activeComponents.demuxer == "mock-demuxer")
        #expect(harness.session.state == .ready)
        await harness.session.shutdown()
    }

    /// A change while the media opens again in the background makes that result stale: the next reselection decides
    /// with the factories registered then, so a demuxer revoked meanwhile never plays.
    @Test func changeDuringReopenIsNotLost() async throws {
        let media = MockMedia(duration: 5)
        let harness = Harness(media: media)
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.session.state == .ready && harness.renders > 0 })
        let gate = MockGate()
        let owner = try add(harness, "gated") { try $0.register(MockDemuxerFactory(id: "gated-demuxer", media: media, makeGate: gate)) }
        #expect(await harness.wait { gate.arrivals.load(ordering: .relaxed) == 1 })

        harness.store.removeAll(ownedBy: owner)
        gate.open()
        try await Task.sleep(for: .milliseconds(200))
        #expect(harness.session.activeComponents.demuxer == "mock-demuxer")
        #expect(harness.events.count { if case .fileLoaded = $0 { true } else { false } } == 1)
        #expect(harness.session.state == .ready)
        await harness.session.shutdown()
    }

    /// Ended, the media opens again at the start, paused, so `play` plays it from there as it would have.
    @Test func endedMediaReopensAtTheStart() async throws {
        let media = MockMedia(duration: 0.5)
        let harness = Harness(media: media, hostClock: ManualHostClock())
        let owner = try add(harness, "preferred") { try $0.register(MockDemuxerFactory(id: "preferred-demuxer", media: media)) }
        try await harness.start()
        #expect(await harness.playAudio { harness.session.state == .ended })

        harness.store.removeAll(ownedBy: owner)
        #expect(await harness.advance(limit: 20_000) { harness.session.activeComponents.demuxer == "mock-demuxer" && harness.session.state == .ready })
        #expect(harness.player.value(of: .playbackPosition) == .zero)
        #expect(harness.player.value(of: .playbackPaused))
        try await harness.player.execute(.play)
        #expect(await harness.playAudio { harness.session.state == .playing && harness.position > 0.1 })
        #expect(harness.events.count { $0 == .endFile(.endOfFile) } == 1)
        #expect(await harness.playAudio { harness.session.state == .ended })
        await harness.session.shutdown()
    }

    /// The media source's module gone, the media opens again with another source.
    @Test func mediaSourceReopens() async throws {
        let harness = Harness(media: MockMedia(duration: 5))
        let owner = try add(harness, "preferred") { try $0.register(MockSourceFactory(id: "preferred-source")) }
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.session.state == .ready && harness.renders > 0 })
        #expect(harness.session.activeComponents.mediaSource == "preferred-source")

        harness.store.removeAll(ownedBy: owner)
        #expect(await harness.wait { harness.session.activeComponents.mediaSource == "mock-source" && harness.session.state == .ready })
        #expect(harness.player.value(of: .playbackPaused))
        await harness.session.shutdown()
    }

    /// Thumbnails open their own pipeline again with the image runtime chosen now.
    @Test func thumbnailsFollowTheImageRuntime() async throws {
        let harness = Harness(media: MockMedia(duration: 5))
        let preferred = MockImageRuntime(id: "preferred-image")
        let owner = try add(harness, "preferred") { try $0.register(preferred) }
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.session.state == .ready })
        let maxSize = PixelSize(width: 32, height: 32)
        #expect(try await harness.player.thumbnail(at: MediaTime(seconds: 0.5), maxSize: maxSize) != nil)
        #expect(preferred.renders.load(ordering: .relaxed) == 1)

        harness.store.removeAll(ownedBy: owner)
        #expect(await harness.wait { preferred.liveRenderers.load(ordering: .relaxed) == 0 })
        // Another keyframe, not in the cache.
        #expect(try await harness.player.thumbnail(at: MediaTime(seconds: 2.5), maxSize: maxSize) != nil)
        #expect(harness.images.renders.load(ordering: .relaxed) == 1)
        #expect(preferred.renders.load(ordering: .relaxed) == 1)
        await harness.session.shutdown()
    }
}

/// Opens like `MockSourceFactory`, counting the opens.
private final class CountingSourceFactory: MediaSourceFactory {
    let opens = Atomic<Int>(0)
    private let base = MockSourceFactory()

    var id: String { base.id }
    var schemes: Set<String> { base.schemes }

    func open(_ url: URL) throws -> any MediaSource {
        opens.add(1, ordering: .relaxed)
        return try base.open(url)
    }
}
