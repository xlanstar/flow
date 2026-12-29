@_spi(Benchmark) @testable import FlowEngine
import CoreVideo
import FlowMedia
import FlowModuleAPI
import Synchronization
import Testing

/// `VideoFrameSink` and `SeekLandingFilter` write to any `VideoFrameWriter`, and wake the Video decode thread through it.
struct VideoFrameWriterTests {
    let shared = PlaybackAtomics(statistics: PlaybackStatistics())
    private let recorder = RecordingFrameWriter()

    func frame(_ index: Int64, generation: Generation) throws -> VideoFrame {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &buffer)
        return try VideoFrame(
            pixelBuffer: #require(buffer), pts: MediaTime(value: index, timescale: 30), duration: MediaTime(value: 1, timescale: 30),
            color: .bt709, geometry: .identity, generation: generation.rawValue
        )
    }

    func time(_ index: Int64) -> Int64 {
        MediaTime(value: index, timescale: 30).nanoseconds
    }

    @Test func sinkWritesTheCurrentGenerationWithItsSeek() throws {
        let sink = VideoFrameSink(writer: recorder, shared: shared)
        let generation = shared.beginGeneration(seekingTo: time(10), landing: .exact)
        try sink.push(frame(9, generation: Generation(generation.rawValue - 1)))
        try sink.push(frame(9, generation: generation))
        sink.framesInFlightDidDecrease()
        sink.finish(generation: generation)
        sink.reset()
        #expect(recorder.events == [
            .wakeProducer,
            .push(pts: time(9), seek: shared.seek),
            .wakeProducerIfLow,
            .finish(generation),
            .reset,
        ], "The stale frame only wakes the decoder; the landing is left to the writer")
    }

    /// docs/architecture/engine.md#batched-wakeups: a held frame left the decoder without reaching the queue, so it wakes the
    /// Video decode thread.
    @Test func landingFilterWakesTheProducerForAHeldFrame() throws {
        let filter = SeekLandingFilter(writer: recorder)
        let generation = shared.beginGeneration(seekingTo: time(10), landing: .exact)
        let seek = shared.seek
        for index in Int64(8)...11 { try filter.push(frame(index, generation: generation), seek: seek) }
        #expect(recorder.events == [
            .wakeProducer,
            .wakeProducer,
            .push(pts: time(10), seek: seek),
            .push(pts: time(11), seek: seek),
        ])
    }

    @Test func landingFilterWritesTheHeldFrameAtTheEnd() throws {
        let filter = SeekLandingFilter(writer: recorder)
        let generation = shared.beginGeneration(seekingTo: time(20), landing: .exact)
        let seek = shared.seek
        try filter.push(frame(15, generation: generation), seek: seek)
        filter.finish(generation)
        #expect(recorder.events == [.wakeProducer, .push(pts: time(15), seek: seek), .finish(generation)])
    }

    @Test func landingFilterResetDropsTheHeldFrame() throws {
        let filter = SeekLandingFilter(writer: recorder)
        let generation = shared.beginGeneration(seekingTo: time(20), landing: .exact)
        try filter.push(frame(15, generation: generation), seek: shared.seek)
        filter.reset()
        filter.finish(generation)
        #expect(recorder.events == [.wakeProducer, .reset, .finish(generation)])
    }

    /// A frame held in one generation is never written in the next, even before the reset reaches the filter.
    @Test func landingFilterDropsAFrameHeldForAnotherSeek() throws {
        let filter = SeekLandingFilter(writer: recorder)
        let held = shared.beginGeneration(seekingTo: time(10), landing: .exact)
        try filter.push(frame(9, generation: held), seek: shared.seek)
        // Past the target, where the held frame would show first if it were of this seek.
        let next = shared.beginGeneration(seekingTo: time(10), landing: .exact)
        let seek = shared.seek
        try filter.push(frame(11, generation: next), seek: seek)
        #expect(recorder.events == [.wakeProducer, .push(pts: time(11), seek: seek)])
    }

    @Test func landingFilterDoesNotEndAnotherSeekWithTheHeldFrame() throws {
        let filter = SeekLandingFilter(writer: recorder)
        let held = shared.beginGeneration(seekingTo: time(10), landing: .exact)
        try filter.push(frame(9, generation: held), seek: shared.seek)
        let next = shared.beginGeneration(seekingTo: time(10), landing: .exact)
        filter.finish(next)
        #expect(recorder.events == [.wakeProducer, .finish(next)])
    }
}

/// Records what reaches it, in order.
private final class RecordingFrameWriter: VideoFrameWriter {
    enum Event: Equatable {
        case push(pts: Int64, seek: SeekEpoch)
        case finish(Generation)
        case reset
        case wakeProducer
        case wakeProducerIfLow
    }

    private let recorded = Mutex<[Event]>([])

    var events: [Event] { recorded.withLock { $0 } }

    let count = 0
    let lowWater = 0

    func push(_ frame: VideoFrame, seek: SeekEpoch) {
        recorded.withLock { $0.append(.push(pts: frame.pts.nanoseconds, seek: seek)) }
    }

    func finish(_ generation: Generation) {
        recorded.withLock { $0.append(.finish(generation)) }
    }

    func reset() {
        recorded.withLock { $0.append(.reset) }
    }

    func wakeProducer() {
        recorded.withLock { $0.append(.wakeProducer) }
    }

    func wakeProducerIfLow() {
        recorded.withLock { $0.append(.wakeProducerIfLow) }
    }
}
