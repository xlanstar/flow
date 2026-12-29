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

/// Seek bar thumbnails with mock modules (docs/architecture/engine.md#thumbnails): a pipeline of their own, made on the first
/// request and released on unload, when idle, or when turned off.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ThumbnailTests {
    static let maxSize = PixelSize(width: 32, height: 32)

    /// MockMedia has a keyframe every 10 frames at 30 fps.
    static func keyframe(_ frame: Int64) -> MediaTime { MediaTime(value: frame, timescale: 30) }

    func loaded(
        _ media: MockMedia = MockMedia(duration: 2),
        videoDecoders: [MockVideoDecoderFactory] = [MockVideoDecoderFactory(id: "mock-hw")],
        images: MockImageRuntime = MockImageRuntime(),
        configure: (inout EngineConfiguration) -> Void = { _ in }
    ) async throws -> Harness {
        let harness = Harness(media: media, videoDecoders: videoDecoders, images: images, configure: configure)
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.player.value(of: .playbackState) == .ready })
        return harness
    }

    func thumbnail(_ harness: Harness, at seconds: Double) async throws -> VideoThumbnail? {
        try await harness.player.thumbnail(at: MediaTime(seconds: seconds), maxSize: Self.maxSize)
    }

    var counts: (Harness) -> (background: Int, renderers: Int, renders: Int) {
        { harness in
            (
                harness.videoDecoders[0].counters.backgroundMakes.load(ordering: .relaxed),
                harness.images.liveRenderers.load(ordering: .relaxed),
                harness.images.renders.load(ordering: .relaxed)
            )
        }
    }

    @Test("Nothing is made before the first request")
    func nothingUntilRequested() async throws {
        let harness = try await loaded()
        try await Task.sleep(for: .milliseconds(50))
        #expect(counts(harness) == (0, 0, 0))
        await harness.session.shutdown()
    }

    @Test("The keyframe at or before the time, fitted to maxSize, from a background decoder and an SDR image plan")
    func keyframeAtOrBefore() async throws {
        let harness = try await loaded()
        let thumbnail = try #require(try await thumbnail(harness, at: 0.5))
        #expect(thumbnail.time == Self.keyframe(10))
        #expect(thumbnail.size == PixelSize(width: 32, height: 18))
        #expect(counts(harness) == (1, 1, 1))
        let first = harness.images.plans.withLock(\.first)
        let plan = try #require(first)
        #expect(plan.output.size == thumbnail.size)
        #expect(plan.output.pixelFormat == .bgra8Unorm)
        await harness.session.shutdown()
    }

    @Test("The decoder outputs a layout the image runtime accepts, which may differ from playback's")
    func negotiatesWithTheImageRuntime() async throws {
        let harness = try await loaded(
            videoDecoders: [
                MockVideoDecoderFactory(id: "hw", support: .hardware, outputFormat: .p010),
                MockVideoDecoderFactory(id: "sw", support: .software),
            ],
            images: MockImageRuntime(acceptedPixelFormats: [.nv12])
        )
        #expect(harness.session.activeComponents.videoDecoder == "hw")
        let thumbnail = try await thumbnail(harness, at: 0.5)
        #expect(thumbnail != nil)
        #expect(harness.videoDecoders.map { $0.counters.backgroundMakes.load(ordering: .relaxed) } == [0, 1])
        #expect(harness.images.plans.withLock(\.first)?.source.pixelFormat == .nv12)
        await harness.session.shutdown()
    }

    @Test("Cached by keyframe: other times of the GOP and repeats render nothing")
    func cachedByKeyframe() async throws {
        let harness = try await loaded()
        let first = try #require(try await thumbnail(harness, at: 0.4))
        let sameGOP = try #require(try await thumbnail(harness, at: 0.6))
        let repeated = try #require(try await thumbnail(harness, at: 0.4))
        #expect(sameGOP.contents === first.contents)
        #expect(repeated.contents === first.contents)
        #expect(counts(harness).renders == 1)
        // Another size starts over.
        _ = try await harness.player.thumbnail(at: MediaTime(seconds: 0.4), maxSize: PixelSize(width: 16, height: 16))
        #expect(counts(harness).renders == 2)
        await harness.session.shutdown()
    }

    @Test("A newer request replaces the one waiting; cancelling one that waits drops it")
    func newestWins() async throws {
        let harness = try await loaded()
        harness.images.holds.store(true, ordering: .relaxed)
        let first = Task { try await thumbnail(harness, at: 0.1) }
        #expect(await harness.wait { harness.session.thumbnailRequests.running })
        let replaced = Task { try await thumbnail(harness, at: 1.0) }
        #expect(await harness.wait { harness.session.thumbnailRequests.waiting })
        let cancelled = Task { try await thumbnail(harness, at: 1.2) }
        await #expect(throws: CancellationError.self) { try await replaced.value }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        let newest = Task { try await thumbnail(harness, at: 1.5) }
        #expect(await harness.wait { harness.session.thumbnailRequests.waiting })

        harness.images.holds.store(false, ordering: .relaxed)
        #expect(try await first.value?.time == Self.keyframe(0))
        #expect(try await newest.value?.time == Self.keyframe(40))
        #expect(counts(harness).renders == 2)
        await harness.session.shutdown()
    }

    @Test("A store change lets the request in progress finish; the next opens the media again")
    func storeChangeFinishesTheRequest() async throws {
        let sources = CancelRecordingSourceFactory()
        let harness = Harness(media: MockMedia(duration: 2), mediaSources: [sources])
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.player.value(of: .playbackState) == .ready })
        harness.images.holds.store(true, ordering: .relaxed)
        let first = Task { try await thumbnail(harness, at: 0.5) }
        #expect(await harness.wait { harness.session.thumbnailRequests.running })
        // A module registering late, e.g. once it found its library.
        harness.store.add(RegistrationOwner(id: "late"))
        #expect(sources.cancels.load(ordering: .relaxed) == 0)
        harness.images.holds.store(false, ordering: .relaxed)
        #expect(try await first.value?.time == Self.keyframe(10))
        _ = try await thumbnail(harness, at: 1.5)
        #expect(counts(harness).background == 2)
        await harness.session.shutdown()
    }

    @Test("Unloading cancels a thumbnail source stalled connecting (docs/architecture/engine.md#interruption)")
    func unloadCancelsAStalledConnect() async throws {
        let stalling = StallingSource(url: URL(filePath: "/stalling.mock"), stall: .connect)
        let harness = Harness(media: MockMedia(duration: 2), mediaSources: [StallingAfterFirstSourceFactory(stalling: stalling)])
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.player.value(of: .playbackState) == .ready })
        let request = Task { try await thumbnail(harness, at: 0.5) }
        try #require(await harness.wait { stalling.isBlocked.load(ordering: .acquiring) })

        try await harness.player.execute(.stop)
        #expect(await harness.wait { stalling.isCancelled })
        // Ends the stall if the session did not, so the test fails rather than hangs.
        stalling.cancel()
        #expect(await (try? request.value) == nil)
        await harness.session.shutdown()
    }

    @Test("Released when idle; playback keeps its decoder")
    func releasedWhenIdle() async throws {
        let harness = try await loaded { $0.thumbnailIdleTimeout = 0.05 }
        _ = try await thumbnail(harness, at: 0.5)
        #expect(await harness.wait { counts(harness).renderers == 0 })
        #expect(harness.videoDecoders[0].counters.live.load(ordering: .relaxed) == 1)
        // Opened again on demand, the cache kept.
        _ = try await thumbnail(harness, at: 0.5)
        _ = try await thumbnail(harness, at: 1.5)
        #expect(counts(harness).background == 2)
        #expect(counts(harness).renders == 2)
        await harness.session.shutdown()
    }

    @Test("Unloading releases the pipeline; without media there are no thumbnails")
    func releasedOnUnload() async throws {
        let harness = try await loaded()
        _ = try await thumbnail(harness, at: 0.5)
        #expect(counts(harness).renderers == 1)
        try await harness.player.execute(.stop)
        #expect(await harness.wait { counts(harness).renderers == 0 && harness.liveDecoders == 0 })
        #expect(try await thumbnail(harness, at: 0.5) == nil)
        await harness.session.shutdown()
    }

    @Test("window.thumbnails off: released and nil")
    func turnedOff() async throws {
        let harness = try await loaded()
        _ = try await thumbnail(harness, at: 0.5)
        try harness.player.set(.windowThumbnails, to: false)
        #expect(await harness.wait { counts(harness).renderers == 0 })
        #expect(try await thumbnail(harness, at: 0.5) == nil)
        try harness.player.set(.windowThumbnails, to: true)
        #expect(try await thumbnail(harness, at: 0.5) != nil)
        await harness.session.shutdown()
    }

    @Test("No thumbnails for audio-only media")
    func audioOnly() async throws {
        let harness = try await loaded(MockMedia(duration: 1, hasVideo: false))
        #expect(try await thumbnail(harness, at: 0.5) == nil)
        #expect(counts(harness) == (0, 0, 0))
        await harness.session.shutdown()
    }
}

/// Opens like `MockSourceFactory`, counting the sources cancelled.
private final class CancelRecordingSourceFactory: MediaSourceFactory {
    private final class Source: MediaSource {
        let base: any MediaSource
        let factory: CancelRecordingSourceFactory

        init(base: any MediaSource, factory: CancelRecordingSourceFactory) {
            self.base = base
            self.factory = factory
        }

        var url: URL { base.url }
        var isSeekable: Bool { base.isSeekable }
        var length: Int64? { base.length }
        func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int { try base.read(into: buffer, at: offset) }
        func cancel() { factory.cancels.add(1, ordering: .relaxed) }
    }

    let cancels = Atomic<Int>(0)
    private let base = MockSourceFactory()

    var id: String { base.id }
    var schemes: Set<String> { base.schemes }

    func open(_ url: URL) throws -> any MediaSource { try Source(base: base.open(url), factory: self) }
}

/// Opens the first URL like `MockSourceFactory`, for playback, and every later one, the thumbnails', as `stalling`.
private final class StallingAfterFirstSourceFactory: MediaSourceFactory {
    private let base = MockSourceFactory()
    private let stalling: StallingSource
    private let opens = Atomic<Int>(0)

    init(stalling: StallingSource) {
        self.stalling = stalling
    }

    var id: String { base.id }
    var schemes: Set<String> { base.schemes }

    func open(_ url: URL) throws -> any MediaSource {
        opens.add(1, ordering: .relaxed).oldValue == 0 ? try base.open(url) : stalling
    }
}
