import CoreVideo
import FlowComponents
import FlowController
import FlowEngine
import FlowFFmpeg
import FlowFile
import FlowMedia
import FlowModuleAPI
import FlowModuleHost
import FlowPlayerAPI
import FlowTestSupport
import FlowVideoToolbox
import Foundation
import Synchronization
import Testing

/// Real modules (File, FFmpeg, VideoToolbox) behind `ModuleHost`, mock audio output and display.
/// `modules` sit before VideoToolbox, so they win ties in preference order.
@MainActor
final class Harness {
    let store = ComponentStore()
    let player = PlayerController()
    let host: ModuleHost
    let outputs: MockAudioOutputFactory
    let runtime = MockDisplayRuntime()
    /// Registered only with `subtitles: true`; libass comes in through `modules`.
    let subtitles = MockSubtitleRendererFactory()
    let session: PlayerSession
    /// The session's, audio output's, and display's clock when virtual; it moves only in `play(until:)`.
    let hostClock: ManualHostClock?
    private(set) var events: [PlayerEvent] = []
    private var eventToken: ObserverToken?

    /// - Parameters:
    ///   - audio: Registers the mock audio output; without it nothing outputs audio.
    ///   - passthrough: Burst formats the mock output takes; it keeps what it plays.
    ///   - capturesAudio: The mock output keeps what it plays, as with `passthrough`.
    ///   - hostClock: A virtual clock, for tests that follow every frame however slow the machine is.
    ///   - moduleStorage: Where `ModuleContext.storage` keeps each module's files; `nil` for none.
    ///   - configure: Changes the engine's configuration, e.g. the Frame Graph's timeouts.
    init(
        display: Bool = true,
        audio: Bool = true,
        modules: [ModuleEntry] = [],
        subtitles: Bool = false,
        passthrough: [PCMFormat] = [],
        capturesAudio: Bool = false,
        hostClock: ManualHostClock? = nil,
        moduleStorage: URL? = nil,
        configure: (inout EngineConfiguration) -> Void = { _ in }
    ) {
        self.hostClock = hostClock
        let clock: any HostClock = hostClock ?? SystemHostClock()
        outputs = MockAudioOutputFactory(passthrough: passthrough, captures: capturesAudio || !passthrough.isEmpty, hostClock: clock)
        host = ModuleHost(
            entries: [ModuleEntry(FileModule.self), ModuleEntry(FFmpegModule.self)] + modules + [ModuleEntry(VideoToolboxModule.self)],
            store: store,
            player: player,
            vocabulary: { [player] registrar in
                let vocabulary = player.makeRegistrar(owner: registrar.owner.id)
                registrar.onRevoke(vocabulary.revoke)
                return vocabulary
            },
            registries: moduleStorage.map { [ModuleDirectoryStorage.provider(root: $0)] } ?? []
        )
        host.activateAll()
        let mocksOwner = RegistrationOwner(id: "mocks")
        store.add(mocksOwner)
        let mocks = store.makeRegistrar(owner: mocksOwner)
        do {
            if audio { try mocks.register(outputs) }
            if subtitles { try mocks.register(self.subtitles) }
            if display {
                try mocks.register(MockPresenterFactory(hostClock: clock))
                try mocks.register(runtime)
            }
        } catch {
            preconditionFailure("A new registrar is never revoked: \(error)")
        }
        var configuration = EngineConfiguration()
        configuration.positionInterval = 0.02
        configure(&configuration)
        session = PlayerSession(store: store, player: player, configuration: configuration, hostClock: clock)
        eventToken = player.onEvent { [weak self] in self?.events.append($0) }
    }

    func load(_ fixture: String, paused: Bool = false) async throws {
        let url = try Fixtures.url(fixture)
        if !store.presenterFactories.isEmpty {
            try await session.attach(PresentationSurface(NSObject()))
        }
        try await player.execute(.load, LoadRequest(url, paused: paused))
    }

    var position: Double { player.value(of: .playbackPosition).seconds }
    var rendered: [RenderLog.Entry] { runtime.renders.snapshot }
    /// Frames the engine reports as skipped, being late: on a slow machine these are not shown, but not lost either.
    var skipped: Int { Int(player.statistics.playback.framesDropped) }

    /// Polls `condition` on the main actor until it holds or `timeout` passes.
    func wait(timeout: Double = 10, _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(timeout)
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    /// Advances the virtual `hostClock` until `condition` holds, only while the threads keep up: the audio output pulled
    /// what is due and the display shows the frame of the moment. A slow machine then delays the test, not the frames.
    func play(until condition: () -> Bool) async -> Bool {
        guard let hostClock else { return false }
        while !condition() {
            guard await wait({ condition() || keepsUp(with: hostClock) }) else { return false }
            hostClock.advance(nanoseconds: MockAudioOutput.period / 2)
            try? await Task.sleep(for: .milliseconds(1))
        }
        return true
    }

    private func keepsUp(with hostClock: ManualHostClock) -> Bool {
        if let output = outputs.last {
            guard let next = output.nextPull, next > hostClock.now() else { return false }
        }
        guard let shown = rendered.last?.pts else { return false }
        // The last frame stays on screen until the media ends.
        let time = min(session.position, player.value(of: .playbackDuration) ?? session.position)
        // Two and a half frames at 30 fps, the longest a frame of the fixtures is on screen
        // (h264-aac-discontinuity.ts, where a segment ends).
        return (time - shown).seconds < 0.08
    }

    /// Waits until a seek restarted playback and its first frame is drawn: `.playing` alone may come before the draw, as
    /// a queued frame counts as shown after `displayWaitLimit` (docs/architecture/engine.md#state-machine-and-seeking).
    /// - Parameter generation: The last generation drawn before the seek; `nil` if none was.
    func waitForRestart(after generation: UInt32?, _ condition: () -> Bool = { true }) async -> Bool {
        let restarted = {
            guard self.session.state == .playing, let drawn = self.rendered.last?.generation else { return false }
            return (generation.map { drawn > $0 } ?? true) && condition()
        }
        return hostClock == nil ? await wait(restarted) : await play(until: restarted)
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct PlaybackTests {
    /// Frames of one generation: IOSurface-backed, expected layout, increasing PTS on the 30 fps grid.
    func checkFrames(_ entries: [RenderLog.Entry], pixelFormat: OSType, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(entries.allSatisfy { $0.surfaceID != nil }, "Zero-copy: every frame is IOSurface-backed", sourceLocation: sourceLocation)
        #expect(entries.allSatisfy { $0.pixelFormat == pixelFormat }, sourceLocation: sourceLocation)
        #expect(entries.allSatisfy { $0.size == PixelSize(width: 320, height: 180) }, sourceLocation: sourceLocation)
        for generation in Set(entries.map(\.generation)) {
            let times = entries.filter { $0.generation == generation }.map(\.pts)
            #expect(
                zip(times, times.dropFirst()).allSatisfy { $0 < $1 },
                "PTS increase in generation \(generation): \(times.map { $0.converted(to: 30).value })",
                sourceLocation: sourceLocation
            )
        }
        #expect(
            entries.allSatisfy { $0.pts == $0.pts.converted(to: 30) },
            "PTS on the 30 fps grid",
            sourceLocation: sourceLocation
        )
    }

    @Test func loadPlaySeekPauseEnd() async throws {
        let harness = Harness()
        try await harness.load("h264-aac.mp4")
        let session = harness.session
        #expect(session.activeComponents.mediaSource == "file")
        #expect(session.activeComponents.demuxer == "ffmpeg")
        #expect(session.activeComponents.videoDecoder == "videotoolbox")
        #expect(session.activeComponents.audioDecoder == "ffmpeg-audio")
        #expect(harness.player.statistics.components == session.activeComponents)
        #expect(harness.player.statistics.video.map { $0.pixelFormat == "nv12" && $0.isNativeLayout } == true)
        #expect(harness.player.value(of: .playbackDuration) == MediaTime(seconds: 2))

        // Play a few hundred ms: frames reach the display and the audio-driven clock advances.
        #expect(await harness.wait { session.state == .playing && harness.position > 0.4 })
        let output = try #require(harness.outputs.last)
        #expect(output.audiblePulls.load(ordering: .relaxed) > 10, "Decoded PCM reaches the output")
        let early = harness.rendered
        #expect(early.count + harness.skipped > 5)
        #expect(early.first?.pts == .zero)
        checkFrames(early, pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)

        // Exact seek: the first frame of the new generation is the one at the target.
        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 1), mode: .exact))
        #expect(await harness.waitForRestart(after: early.last?.generation))
        let seekGeneration = try #require(harness.rendered.last?.generation)
        #expect(seekGeneration > (early.last?.generation ?? 0))
        #expect(harness.rendered.first { $0.generation == seekGeneration }?.pts == MediaTime(seconds: 1))
        #expect(await harness.wait { harness.position > 1.2 })

        // Pause: the clock stops and stays.
        try await harness.player.execute(.pause)
        #expect(session.state == .paused)
        try await Task.sleep(for: .milliseconds(50))
        let pausedAt = harness.position
        try await Task.sleep(for: .milliseconds(150))
        #expect(harness.position == pausedAt)

        // Resume to the end.
        try await harness.player.execute(.play)
        #expect(await harness.wait { session.state == .ended })
        #expect(harness.events.last == .endFile(.endOfFile))
        let all = harness.rendered
        checkFrames(all, pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        #expect(all.last?.pts == MediaTime(value: 59, timescale: 30))
        #expect(harness.position > 1.9)
        await session.shutdown()
    }

    @Test func hevcMain10PlaysToEnd() async throws {
        let harness = Harness()
        try await harness.load("hevc10-aac.mov")
        #expect(await harness.wait { harness.session.state == .playing && harness.position > 0.3 })
        #expect(harness.session.displayPlan?.source.pixelFormat == .p010)
        let video = try #require(harness.player.statistics.video)
        #expect(video.source.bitDepth == 10 && video.source.chromaFormat == .yuv420)
        #expect(video.pixelFormat == "p010" && !video.isNativeLayout, "VideoToolbox converts from its native packed p420")
        #expect(await harness.wait { harness.session.state == .ended })
        let all = harness.rendered
        checkFrames(all, pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        #expect(all.last?.pts == MediaTime(value: 59, timescale: 30))
        await harness.session.shutdown()
    }

    /// FFmpeg reports 4:0:0 from the SPS; VideoToolbox plays it as luma only, its native layout.
    @Test func monochromePlaysToEnd() async throws {
        let harness = Harness()
        try await harness.load("h264-gray.mp4")
        #expect(harness.session.activeComponents.videoDecoder == "videotoolbox")
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(harness.session.displayPlan?.source.pixelFormat == .gray)
        let video = try #require(harness.player.statistics.video)
        #expect(video.source.chromaFormat == .monochrome && video.pixelFormat == "gray" && video.isNativeLayout)
        let all = harness.rendered
        checkFrames(all, pixelFormat: kCVPixelFormatType_OneComponent8)
        #expect(all.last?.pts == MediaTime(value: 59, timescale: 30))
        await harness.session.shutdown()
    }

    struct RangeExtensionCase: Sendable, CustomTestStringConvertible {
        var fixture: String
        var chroma: ChromaFormat
        var bitDepth: Int
        var layout: VideoPixelFormat
        var pixelFormat: OSType
        var isNative: Bool

        var testDescription: String { fixture }
    }

    /// HEVC format range extensions: 4:2:2 and 4:4:4 in their own layout, monochrome as luma only like H.264's.
    @Test(arguments: [
        RangeExtensionCase(
            fixture: "hevc-gray.mp4", chroma: .monochrome, bitDepth: 8, layout: .gray,
            pixelFormat: kCVPixelFormatType_OneComponent8, isNative: true
        ),
        RangeExtensionCase(
            fixture: "hevc10-gray.mp4", chroma: .monochrome, bitDepth: 10, layout: .gray10,
            pixelFormat: kCVPixelFormatType_OneComponent10, isNative: true
        ),
        RangeExtensionCase(
            fixture: "hevc-yuv422.mp4", chroma: .yuv422, bitDepth: 8, layout: .nv16,
            pixelFormat: kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange, isNative: true
        ),
        RangeExtensionCase(
            fixture: "hevc10-yuv422.mp4", chroma: .yuv422, bitDepth: 10, layout: .p210,
            pixelFormat: kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, isNative: false
        ),
        RangeExtensionCase(
            fixture: "hevc-yuv444.mp4", chroma: .yuv444, bitDepth: 8, layout: .nv24,
            pixelFormat: kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange, isNative: true
        ),
        RangeExtensionCase(
            fixture: "hevc10-yuv444.mp4", chroma: .yuv444, bitDepth: 10, layout: .p410,
            pixelFormat: kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange, isNative: false
        ),
    ])
    func hevcRangeExtensionPlaysToEnd(_ testCase: RangeExtensionCase) async throws {
        try await playsToEnd(testCase)
    }

    /// Played to the end by VideoToolbox in the expected layout, every frame shown.
    private func playsToEnd(_ testCase: RangeExtensionCase) async throws {
        let harness = Harness()
        try await harness.load(testCase.fixture)
        #expect(harness.session.activeComponents.videoDecoder == "videotoolbox")
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(harness.session.displayPlan?.source.pixelFormat == testCase.layout)
        let video = try #require(harness.player.statistics.video)
        #expect(video.source.chromaFormat == testCase.chroma && video.source.bitDepth == testCase.bitDepth)
        #expect(video.pixelFormat == testCase.layout.name && video.isNativeLayout == testCase.isNative)
        let all = harness.rendered
        checkFrames(all, pixelFormat: testCase.pixelFormat)
        #expect(all.last?.pts == MediaTime(value: 59, timescale: 30))
        await harness.session.shutdown()
    }

    /// ProRes (no configuration record, intra-only): 4:2:2 and 4:4:4 in VideoToolbox's native 16-bit layouts; the 12-bit
    /// 4444 keeps its bits but not its alpha, converted from `y416`.
    @Test(.requiresVideoToolboxDecoder(for: "prores-422hq.mov", "prores-4444.mov"), arguments: [
        RangeExtensionCase(
            fixture: "prores-422hq.mov", chroma: .yuv422, bitDepth: 10, layout: .p216,
            pixelFormat: kCVPixelFormatType_422YpCbCr16BiPlanarVideoRange, isNative: true
        ),
        RangeExtensionCase(
            fixture: "prores-4444.mov", chroma: .yuv444, bitDepth: 12, layout: .p416,
            pixelFormat: kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange, isNative: false
        ),
    ])
    func proResPlaysToEnd(_ testCase: RangeExtensionCase) async throws {
        try await playsToEnd(testCase)
    }

    /// VP9 in MP4: the configuration record comes from the first keyframe, and VideoToolbox's supplemental decoder
    /// gives one frame per packet, superframes with hidden alt-ref frames included.
    @Test(.requiresHardwareVP9, arguments: [
        RangeExtensionCase(
            fixture: "vp9-aac.mp4", chroma: .yuv420, bitDepth: 8, layout: .nv12,
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, isNative: true
        ),
        RangeExtensionCase(
            fixture: "vp9-10bit-pq.mp4", chroma: .yuv420, bitDepth: 10, layout: .p010,
            pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, isNative: false
        ),
    ])
    func vp9PlaysToEnd(_ testCase: RangeExtensionCase) async throws {
        try await playsToEnd(testCase)
    }

    @Test(.requiresHardwareVP9)
    func vp9SeeksExactly() async throws {
        let harness = Harness()
        try await harness.load("vp9-aac.mp4")
        #expect(await harness.wait { harness.session.state == .playing && harness.position > 0.2 })
        #expect(harness.player.statistics.video?.source.profile == 0)
        let before = harness.rendered.last?.generation
        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 1.2), mode: .exact))
        #expect(await harness.waitForRestart(after: before))
        let generation = try #require(harness.rendered.last?.generation)
        #expect(harness.rendered.first { $0.generation == generation }?.pts == MediaTime(seconds: 1.2))
        #expect(await harness.wait { harness.session.state == .ended })
        checkFrames(harness.rendered, pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        await harness.session.shutdown()
    }

    @Test func pausedKeyframeSeekShowsOneFrame() async throws {
        let harness = Harness()
        try await harness.load("h264-video-only.mp4", paused: true)
        #expect(await harness.wait { harness.session.state == .ready && harness.rendered.count == 1 })
        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 1.2), mode: .keyframe))
        #expect(await harness.wait { harness.session.state == .ready && harness.rendered.count == 2 })
        // Lands on the keyframe at 1.0 s; position follows the frame on screen.
        #expect(harness.rendered.last?.pts == MediaTime(seconds: 1))
        #expect(await harness.wait { harness.position == 1 })
        await harness.session.shutdown()
    }

    @Test func audioOnlyWithoutDisplay() async throws {
        let harness = Harness(display: false)
        try await harness.load("alac-audio-only.m4a")
        #expect(harness.session.activeComponents.videoDecoder == nil)
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(harness.position > 1.9)
        await harness.session.shutdown()
    }

    /// docs/architecture/audio.md#audio-graph: a loud 5.1 track, downmixed to 2.2× full scale by the decoder, is limited to
    /// full scale before the output rather than attenuated.
    @Test func loudSurroundDownmixStaysWithinFullScale() async throws {
        let harness = Harness(display: false, capturesAudio: true)
        try await harness.load("pcm-bluray-51-loud.m2ts")
        #expect(await harness.wait { harness.session.state == .ended })
        let output = try #require(harness.outputs.last)
        await harness.session.shutdown()

        let peak = output.captured.withLock { $0.map(abs).max() ?? 0 }
        #expect(peak <= 1, "Peak \(peak)")
        #expect(peak > 0.99, "Peak \(peak)")
    }

    /// docs/architecture/player-api.md#commands-and-properties: a file FFmpeg cannot open leaves the playing media alone.
    @Test func unopenableFileKeepsThePlayingMedia() async throws {
        let harness = Harness()
        try await harness.load("h264-video-only.mp4")
        #expect(await harness.wait { harness.session.state == .playing && harness.position > 0.1 })
        let text = FileManager.default.temporaryDirectory.appending(path: "flow-\(UUID().uuidString).mp4")
        try Data("not a video".utf8).write(to: text)
        defer { try? FileManager.default.removeItem(at: text) }

        do {
            try await harness.player.execute(.load, LoadRequest(text))
            Issue.record("Loaded a text file")
        } catch let error as PlayerError {
            #expect(error.code == .unsupportedFormat)
        }
        #expect(harness.session.state == .playing)
        #expect(try harness.player.value(of: .playbackPath) == (Fixtures.url("h264-video-only.mp4")).path(percentEncoded: false))
        await harness.session.shutdown()
    }

    @Test func rotationReachesThePlan() async throws {
        let harness = Harness()
        try await harness.load("h264-rotate90.mp4", paused: true)
        #expect(await harness.wait { harness.rendered.count == 1 })
        #expect(harness.session.displayPlan?.geometry.rotation == .clockwise90)
        #expect(harness.session.displayPlan?.geometry.displaySize == PixelSize(width: 180, height: 320))
        #expect(harness.player.value(of: .videoDisplaySize) == PixelSize(width: 180, height: 320))
        await harness.session.shutdown()
    }
}
