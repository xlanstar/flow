import FlowComponents
import FlowController
import FlowEngine
import FlowLibass
import FlowMedia
import FlowModuleAPI
import FlowModuleHost
import FlowPlayerAPI
import FlowTestSupport
import Synchronization
import Testing

/// Module offering a hardware H.264/HEVC decoder ahead of VideoToolbox.
private final class MockDecoderModule: FlowModule {
    static let id = "test.mock-decoder"
    static let name = "Mock decoder"
    static let factory = MockVideoDecoderFactory(id: "mock-video")

    init() {}

    func activate(_ context: ModuleContext) throws {
        try context.components.register(Self.factory)
    }

    func deactivate() {}
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ModuleTests {
    /// Audio is not required (docs/architecture/modules.md#module-model): without an audio output, video plays alone and audio
    /// alone has no playable track.
    @Test func videoPlaysWithoutAudioModules() async throws {
        let harness = Harness(audio: false)
        #expect(harness.store.missing(ComponentKind.required).isEmpty)
        #expect(harness.store.missing([.audioOutput]) == [.audioOutput])

        try await harness.load("h264-aac.mp4")
        #expect(harness.session.activeComponents.audioDecoder == nil)
        #expect(await harness.wait { harness.session.state == .playing && harness.position > 0.3 })
        #expect(harness.rendered.count + harness.skipped > 5)

        do {
            try await harness.player.execute(.load, LoadRequest(Fixtures.url("alac-audio-only.m4a")))
            Issue.record("Loaded audio without an output")
        } catch let error as PlayerError {
            #expect(error.code == .noPlayableTrack)
        }
        await harness.session.shutdown()
    }

    /// docs/architecture/modules.md#enabling-and-disabling: disabling switches the decoder of the media playing at once; enabling
    /// again switches back, its place in preference order restored. Paused, the frame at the position shows again.
    @Test func disablingModuleSwitchesDecoderAtOnce() async throws {
        let harness = Harness(modules: [ModuleEntry(MockDecoderModule.self)])
        let session = harness.session
        try await harness.load("h264-video-only.mp4", paused: true)
        #expect(session.activeComponents.videoDecoder == "mock-video")
        #expect(await harness.wait { harness.rendered.last?.size == PixelSize(width: 64, height: 36) })

        try harness.host.setEnabled(false, module: MockDecoderModule.id)
        #expect(!harness.store.videoDecoderFactories.contains { $0.id == "mock-video" })
        #expect(await harness.wait { session.activeComponents.videoDecoder == "videotoolbox" })
        #expect(await harness.wait { harness.rendered.last?.size == PixelSize(width: 320, height: 180) })

        try harness.host.setEnabled(true, module: MockDecoderModule.id)
        #expect(await harness.wait { session.activeComponents.videoDecoder == "mock-video" })
        #expect(await harness.wait { harness.rendered.last?.size == PixelSize(width: 64, height: 36) })
        #expect(session.state == .ready)
        try await harness.player.execute(.play)
        #expect(await harness.wait { session.state == .ended })
        await session.shutdown()
    }

    /// Disabling libass while it draws: the subtitle track plays on with the next renderer.
    @Test func disablingLibassSwitchesTheRendererAtOnce() async throws {
        let harness = Harness(modules: [ModuleEntry(LibassModule.self)], subtitles: true)
        let session = harness.session
        try await harness.load("h264-movtext.mp4", paused: true)
        #expect(await harness.wait { session.state == .ready })
        #expect(session.activeComponents.subtitleRenderer == "libass")

        try harness.host.setEnabled(false, module: LibassModule.id)
        #expect(await harness.wait { session.activeComponents.subtitleRenderer == "mock-subtitle-renderer" })
        #expect(harness.player.value(of: .subTrack) == 1)
        try await harness.player.execute(.play)
        #expect(await harness.wait { session.state == .ended })
        #expect(harness.subtitles.log.added.withLock { $0 }.contains("Third"))
        await session.shutdown()
    }
}
