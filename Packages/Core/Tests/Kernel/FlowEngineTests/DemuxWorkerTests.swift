@_spi(Benchmark) @testable import FlowEngine
import FlowMedia
import FlowModuleAPI
import FlowTestSupport
import Foundation
import Synchronization
import Testing

@Suite(.timeLimit(.minutes(1)))
struct DemuxWorkerTests {
    /// Scrubbing while the Demux thread is stuck in slow I/O: the latest seek is applied once it returns, however many
    /// came in between.
    @Test func latestSeekSurvivesABurst() async throws {
        let demuxer = SlowDemuxer(MockDemuxer(media: MockMedia(duration: 10)))
        demuxer.setEnabledTracks([0, 1])
        let shared = PlaybackAtomics(statistics: PlaybackStatistics())
        let wakeup = Wakeup()
        let queues = (0..<2).map {
            PacketQueue(trackIndex: $0, capacity: 64, lowWater: 0, consumerWakeup: Wakeup(), producerWakeup: wakeup)
        }
        let worker = DemuxWorker(
            source: PacketSource(source: nil, demuxer: demuxer),
            wakeup: wakeup, shared: shared, queues: queues, subtitles: [], readahead: 8, onError: { _ in }
        )
        demuxer.held.store(true, ordering: .releasing)
        let thread = DataThread(name: "Flow.Demux", qualityOfService: .userInitiated) { worker.run() }
        thread.start()
        try await eventually { demuxer.blocked.load(ordering: .acquiring) }

        var target = MediaTime.zero
        for index in 1...40 {
            target = MediaTime(seconds: Double(index) * 0.2)
            let generation = shared.beginGeneration(seekingTo: target.nanoseconds, landing: .keyframe)
            worker.requestSeek(.init(target: target, mode: .keyframe, generation: generation))
        }
        demuxer.held.store(false, ordering: .releasing)
        let latest = shared.currentGeneration
        // Packets read before the seek stay queued for the consumer to drop.
        func readsLatest() -> Bool {
            (0..<queues[0].ring.count).contains { offset in
                if case .packet(let packet) = queues[0].ring.peek(offset) { Generation(packet.generation) == latest } else { false }
            }
        }
        try await eventually(readsLatest)
        #expect(demuxer.seeks.withLock { $0.last } == target)

        shared.stopping.store(true, ordering: .releasing)
        worker.requestStop()
        await thread.join()
    }
}

/// A read stalled on I/O: stopping cancels the source, so the thread exits without the read returning data, and the
/// error the cancelled read throws is not reported.
@Suite(.timeLimit(.minutes(1)))
struct DemuxCancellationTests {
    @Test func stopCancelsAStalledRead() async throws {
        let source = StallingSource()
        let demuxer = SourceReadingDemuxer(source: source)
        let shared = PlaybackAtomics(statistics: PlaybackStatistics())
        let wakeup = Wakeup()
        let queue = PacketQueue(trackIndex: 0, capacity: 8, lowWater: 0, consumerWakeup: Wakeup(), producerWakeup: wakeup)
        let errors = Atomic<Int>(0)
        let worker = DemuxWorker(
            source: PacketSource(source: source, demuxer: demuxer),
            wakeup: wakeup, shared: shared, queues: [queue], subtitles: [], readahead: 4,
            onError: { _ in errors.add(1, ordering: .relaxed) }
        )
        let thread = DataThread(name: "Flow.Demux", qualityOfService: .userInitiated) { worker.run() }
        thread.start()
        try await eventually { source.isBlocked.load(ordering: .acquiring) }

        shared.stopping.store(true, ordering: .releasing)
        worker.requestStop()
        await thread.join()
        #expect(errors.load(ordering: .relaxed) == 0)
        #expect(queue.ring.isEmpty)
    }

    /// Targets added after `cancel()` are cancelled at once; `disarm()` lets go without cancelling.
    @Test func cancellationReachesLateTargets() {
        let cancellation = MediaCancellation()
        let early = StallingSource()
        cancellation.add(early)
        cancellation.cancel()
        #expect(cancellation.isCancelled)
        #expect(throws: (any Error).self) { try early.read(into: UnsafeMutableRawBufferPointer(start: nil, count: 0), at: 0) }
        let late = StallingSource()
        cancellation.add(late)
        #expect(throws: (any Error).self) { try late.read(into: UnsafeMutableRawBufferPointer(start: nil, count: 0), at: 0) }

        let disarmed = MediaCancellation()
        let kept = CountingSource()
        disarmed.add(kept)
        disarmed.disarm()
        disarmed.cancel()
        #expect(kept.cancels.load(ordering: .relaxed) == 0)
    }
}

/// Reads its source for every packet.
private final class SourceReadingDemuxer: Demuxer, @unchecked Sendable {
    private let source: any MediaSource

    init(source: any MediaSource) {
        self.source = source
    }

    var tracks: [Track] { [] }

    func setEnabledTracks(_ indices: Set<Int>) {}

    func readPacket() throws -> Packet? {
        var byte: UInt8 = 0
        _ = try withUnsafeMutableBytes(of: &byte) { try source.read(into: $0, at: 0) }
        return nil
    }

    func seek(to time: MediaTime, mode: SeekMode) throws {}
}

private final class CountingSource: MediaSource {
    let cancels = Atomic<Int>(0)
    var url: URL { URL(filePath: "/counting") }
    var isSeekable: Bool { true }
    var length: Int64? { nil }

    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int { 0 }

    func cancel() {
        cancels.add(1, ordering: .relaxed)
    }
}

/// Blocks in `readPacket` while `held`, like a read stuck on slow I/O; records seek targets.
// @unchecked: the wrapped demuxer is used by the Demux thread only; the rest is synchronized.
private final class SlowDemuxer: Demuxer, @unchecked Sendable {
    let held = Atomic<Bool>(false)
    let blocked = Atomic<Bool>(false)
    let seeks = Mutex<[MediaTime]>([])
    private let base: MockDemuxer

    init(_ base: MockDemuxer) {
        self.base = base
    }

    var tracks: [Track] { base.tracks }

    func setEnabledTracks(_ indices: Set<Int>) {
        base.setEnabledTracks(indices)
    }

    func readPacket() throws -> Packet? {
        while held.load(ordering: .acquiring) {
            blocked.store(true, ordering: .releasing)
            Thread.sleep(forTimeInterval: 0.001)
        }
        return try base.readPacket()
    }

    func seek(to time: MediaTime, mode: SeekMode) throws {
        seeks.withLock { $0.append(time) }
        try base.seek(to: time, mode: mode)
    }
}

/// `PacketRouter` on its own: rings per track and subtitle slot, and what a re-read drops.
struct PacketRouterTests {
    func packet(_ track: Int, _ seconds: Double) -> Packet {
        let time = MediaTime(seconds: seconds)
        return Packet(
            trackIndex: track,
            pts: time,
            dts: time,
            duration: nil,
            isKeyframe: true,
            bytes: UnsafeRawBufferPointer(start: nil, count: 0),
            owner: Owner()
        )
    }

    func queue(_ track: Int) -> PacketQueue {
        PacketQueue(trackIndex: track, capacity: 8, lowWater: 0, consumerWakeup: Wakeup(), producerWakeup: Wakeup())
    }

    func times(_ queue: PacketQueue) -> [MediaTime?] {
        var times: [MediaTime?] = []
        while case .packet(let packet)? = queue.pop() { times.append(packet.pts) }
        return times
    }

    @Test func rereadSkipsWhatWasRead() {
        let video = queue(0)
        let subtitle = queue(2)
        let router = PacketRouter(queues: [video], subtitles: [nil])
        router.route(packet(0, 0))
        router.route(packet(0, 1))
        router.route(packet(2, 0.5))
        #expect(subtitle.ring.isEmpty, "Not routed before its slot is")

        router.setSubtitle(subtitle, slot: 0)
        #expect(router.enabledTracks == [0, 2])
        #expect(router.rereadTarget(from: .init(seconds: 2)) == .init(seconds: 1))
        router.beginReread()
        for time in [0.0, 0.5, 1, 2] {
            router.route(packet(0, time))
        }
        router.route(packet(2, 0.5))
        #expect(times(video) == [0, 1, 2].map { MediaTime(seconds: $0) })
        #expect(times(subtitle) == [MediaTime(seconds: 0.5)])
    }

    @Test func endMarkersOnlyForVideoAndAudio() {
        let video = queue(0)
        let subtitle = queue(2)
        let router = PacketRouter(queues: [video], subtitles: [subtitle])
        router.finishStream()
        #expect(router.atEnd)
        #expect(subtitle.ring.isEmpty)
        guard case .end? = video.pop() else {
            Issue.record("Expected an end marker")
            return
        }
    }
}

private final class Owner: Sendable {}

/// `ThumbnailWorker.cancel()` from another thread ends a job stalled reading the media (docs/architecture/engine.md#thumbnails).
@Suite(.timeLimit(.minutes(1)))
struct ThumbnailCancellationTests {
    @Test func cancelEndsAStalledJob() async throws {
        let sources = StallingSourceFactory()
        let worker = ThumbnailWorker(ThumbnailWorker.Source(
            url: URL(filePath: "/stalling.mock"),
            mediaSources: [sources],
            demuxers: [ReadingDemuxerFactory()],
            videoDecoders: [MockVideoDecoderFactory(id: "mock-hw")],
            imageRuntimes: [MockImageRuntime()]
        ))
        let job = ThumbnailWorker.Job(time: .zero, size: PixelSize(width: 32, height: 32), rotation: .none, cached: [])
        // Off the cooperative pool, as `ThumbnailService` runs jobs: this one blocks until cancelled.
        let result = Task { await offPool { Result { try worker.run(job) } } }
        try await eventually { sources.source.isBlocked.load(ordering: .acquiring) }
        worker.cancel()
        guard case .failure = await result.value else {
            Issue.record("A cancelled job throws")
            return
        }
    }
}
