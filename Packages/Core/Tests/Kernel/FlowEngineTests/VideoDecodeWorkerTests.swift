@_spi(Benchmark) @testable import FlowEngine
import CoreVideo
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import Foundation
import Synchronization
import Testing

/// Backpressure counts frames inside an asynchronous decoder (`VideoDecoder.framesInFlight`).
@Suite(.timeLimit(.minutes(1)))
struct VideoDecodeWorkerTests {
    static let highWater = 3

    @Test func framesInFlightCountTowardHighWater() async throws {
        let harness = try DecodeHarness(decoder: HoldingDecoder())
        let decoder = harness.decoder
        // One frame queued: the worker may add `highWater - 1` in flight, no more.
        try harness.sink.push(harness.frame(pts: -1))
        harness.feed(10)
        harness.start()
        try await eventually { decoder.decoded.load(ordering: .relaxed) == 2 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(decoder.decoded.load(ordering: .relaxed) == 2)

        // Dropped inside the decoder: nothing reaches the queue, so only the decoder's call can wake the worker.
        decoder.release(pushing: false)
        try await eventually { decoder.decoded.load(ordering: .relaxed) == 3 }

        // Returned to the queue: queued plus in flight is unchanged, so no more packets.
        decoder.release(pushing: true)
        try await Task.sleep(for: .milliseconds(50))
        #expect(decoder.decoded.load(ordering: .relaxed) == 3)
        #expect(harness.queue.count == 2)
        #expect(decoder.framesInFlight == 1)

        // Queue drained by the Render thread: an empty queue always admits packets.
        while harness.queue.pop() != nil {}
        try await eventually { decoder.decoded.load(ordering: .relaxed) == 10 }
        await harness.stop()
    }

    /// A decoder that returns a frame only after more packets (VideoToolbox temporal processing) holds more frames than
    /// the high water; the empty-queue rule keeps decoding going.
    @Test func decoderHoldingFramesForMoreInputDoesNotDeadlock() async throws {
        let harness = try DecodeHarness(decoder: HoldingDecoder(lag: Self.highWater + 1))
        let count = 30
        harness.feed(count)
        harness.end()
        harness.start()
        var consumed: [Int64] = []
        let deadline = ContinuousClock.now + .seconds(10)
        while !harness.shared.videoEnded.isSet(for: 1) || !harness.queue.isEmpty {
            #expect(ContinuousClock.now < deadline, "Decoding stalled after \(consumed.count) frames")
            guard ContinuousClock.now < deadline else { break }
            // Like the Render thread; taking a frame wakes the decoder.
            if let frame = harness.queue.pop() { consumed.append(frame.pts.value) }
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(consumed == (0..<Int64(count)).map(\.self))
        #expect(harness.decoder.framesInFlight == 0)
        #expect(harness.shared.statistics.snapshot().framesOverflowed == 0)
        await harness.stop()
    }

    /// docs/architecture/engine.md#frame-budget: a decoder holding back the most frames the contract allows pushes them all at
    /// once on `drain`, and the queue the budget sizes takes them.
    @Test func queueTakesTheLongestOutputDelay() async throws {
        let budget = VideoFrameBudget(highWater: Self.highWater, displayFramesInFlight: 0)
        let delay = VideoDecoderLimits.maxOutputDelay
        let harness = try DecodeHarness(decoder: HoldingDecoder(delay: delay), capacity: budget.display.queueCapacity)
        // Within the packet ring, with the end.
        let count = delay * 2
        harness.feed(count)
        harness.end()
        harness.start()
        // Nothing taken until every packet is in: the decoder holds `delay` frames, the queue the high water.
        try await eventually { harness.decoder.decoded.load(ordering: .relaxed) == delay + Self.highWater }
        var consumed: [Int64] = []
        let deadline = ContinuousClock.now + .seconds(10)
        while !harness.shared.videoEnded.isSet(for: 1) || !harness.queue.isEmpty {
            #expect(ContinuousClock.now < deadline, "Decoding stalled after \(consumed.count) frames")
            guard ContinuousClock.now < deadline else { break }
            if let frame = harness.queue.pop() { consumed.append(frame.pts.value) }
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(consumed == (0..<Int64(count)).map(\.self))
        #expect(harness.shared.statistics.snapshot().framesOverflowed == 0)
        await harness.stop()
    }

    /// Taking frames to the low water wakes the worker, which refills to the high water in one burst; when it stops is
    /// `RefillTests`.
    @Test func refillsFromLowWaterInBursts() async throws {
        let harness = try DecodeHarness(decoder: HoldingDecoder(lag: 0), highWater: 5, lowWater: 2)
        let decoder = harness.decoder
        harness.feed(20)
        harness.start()
        try await eventually { decoder.decoded.load(ordering: .relaxed) == 5 }

        for _ in 0..<3 { _ = harness.queue.pop() }
        try await eventually { decoder.decoded.load(ordering: .relaxed) == 8 }
        // `decoded` counts before the push; wait for the frame to reach the queue.
        try await eventually { harness.queue.count == 5 }
        await harness.stop()
    }

    @Test func seekFlushesFramesInFlight() async throws {
        let harness = try DecodeHarness(decoder: HoldingDecoder())
        let decoder = harness.decoder
        harness.feed(4)
        harness.start()
        // Nothing queued, so every packet goes in even though the decoder keeps them.
        try await eventually { decoder.framesInFlight == 4 }

        _ = harness.shared.beginGeneration(seekingTo: 0, landing: .keyframe)
        harness.feed(2, generation: 2)
        try await eventually { decoder.decoded.load(ordering: .relaxed) == 6 }
        #expect(decoder.flushes.load(ordering: .relaxed) == 1)
        #expect(decoder.framesInFlight == 2, "Only the new generation's frames")
        await harness.stop()
    }

    /// docs/architecture/engine.md#decoding: after `resetRequired` the worker reports it once and feeds nothing more of
    /// that generation; the next generation flushes the same decoder and resumes.
    @Test func resetWaitsForTheNextGeneration() async throws {
        let harness = try DecodeHarness(decoder: HoldingDecoder(lag: 0, resetsAtCall: 3), highWater: 10)
        let decoder = harness.decoder
        harness.feed(6)
        harness.start()
        try await eventually { harness.reports.resets.withLock { $0 } == [1] }
        try await Task.sleep(for: .milliseconds(50))
        #expect(decoder.decoded.load(ordering: .relaxed) == 2, "Packets after the reset wait for the seek")
        #expect(decoder.flushes.load(ordering: .relaxed) == 0)

        _ = harness.shared.beginGeneration(seekingTo: 0, landing: .keyframe)
        harness.feed(2, generation: 2)
        try await eventually { decoder.decoded.load(ordering: .relaxed) == 4 }
        #expect(decoder.flushes.load(ordering: .relaxed) == 1)
        #expect(harness.reports.resets.withLock { $0 } == [1])
        #expect(harness.reports.failures.load(ordering: .relaxed) == 0)
        await harness.stop()
    }
}

// MARK: Helpers

/// Keeps decoded frames in flight until `release` or, with `lag`, until that many newer packets arrived. With `delay`,
/// holds that many frames out of flight instead (`outputDelay`), pushing the oldest on each `decode` and all on `drain`.
private final class HoldingDecoder: VideoDecoder, @unchecked Sendable {
    let outputFormat = VideoPixelFormat.nv12
    let outputIsNative = true
    let outputDelay: Int
    let decoded = Atomic<Int>(0)
    let flushes = Atomic<Int>(0)
    private let inFlight = Atomic<Int>(0)
    private let held = Mutex<[VideoFrame]>([])
    private let lag: Int?
    /// 1-based `decode` call that throws `VideoDecoderError.resetRequired`.
    private let resetsAtCall: Int?
    private var calls = 0
    private let buffer: CVPixelBuffer
    // Set before the worker starts.
    var sink: (any FrameSink)?

    init(lag: Int? = nil, resetsAtCall: Int? = nil, delay: Int = 0) throws {
        self.lag = lag
        outputDelay = delay
        self.resetsAtCall = resetsAtCall
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        self.buffer = try #require(buffer)
    }

    var framesInFlight: Int { inFlight.load(ordering: .acquiring) }

    func decode(_ packet: Packet) throws {
        calls += 1
        if calls == resetsAtCall { throw VideoDecoderError.resetRequired }
        let frame = VideoFrame(
            pixelBuffer: buffer, pts: packet.pts ?? .zero, duration: MediaTime(value: 1, timescale: 30),
            color: .bt709, geometry: .identity, generation: packet.generation
        )
        let count = held.withLock {
            $0.append(frame)
            return $0.count
        }
        decoded.wrappingAdd(1, ordering: .relaxed)
        guard outputDelay == 0 else {
            if count > outputDelay { sink?.push(held.withLock { $0.removeFirst() }) }
            return
        }
        inFlight.wrappingAdd(1, ordering: .relaxed)
        if let lag, count > lag { release(pushing: true) }
    }

    func drain() throws {
        if outputDelay > 0 {
            let frames = held.withLock { frames in
                defer { frames.removeAll() }
                return frames
            }
            for frame in frames { sink?.push(frame) }
        }
        while framesInFlight > 0 { release(pushing: true) }
    }

    func flush() {
        held.withLock { $0.removeAll() }
        inFlight.store(0, ordering: .relaxed)
        flushes.wrappingAdd(1, ordering: .relaxed)
    }

    /// Returns the oldest frame as the decoder's callback would: pushed, or dropped.
    func release(pushing: Bool) {
        guard let frame = held.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) else { return }
        if pushing { sink?.push(frame) }
        inFlight.wrappingSubtract(1, ordering: .releasing)
        if !pushing { sink?.framesInFlightDidDecrease() }
    }
}

/// What the worker reported to the control plane.
private final class Reports: Sendable {
    /// Generations of `onReset` calls.
    let resets = Mutex<[UInt32]>([])
    let failures = Atomic<Int>(0)
}

private final class DecodeHarness: Sendable {
    let decoder: HoldingDecoder
    let shared = PlaybackAtomics(statistics: PlaybackStatistics())
    let packets = PacketQueue(trackIndex: 0, capacity: 64, lowWater: 0, consumerWakeup: Wakeup(), producerWakeup: Wakeup())
    let queue: FrameQueue
    let sink: VideoFrameSink<SeekLandingFilter<FrameQueueWriter>>
    let worker: VideoDecodeWorker<SeekLandingFilter<FrameQueueWriter>>
    let reports = Reports()
    private let exited = Atomic<Bool>(false)
    private let fed = Atomic<Int64>(0)

    /// Default: no hysteresis, one packet per frame taken.
    init(decoder: HoldingDecoder, highWater: Int = VideoDecodeWorkerTests.highWater, lowWater: Int? = nil, capacity: Int = 16) {
        self.decoder = decoder
        shared.setTracks(video: true, audio: false)
        queue = FrameQueue(capacity: capacity, lowWater: lowWater ?? highWater - 1, producerWakeup: packets.consumerWakeup)
        let writer = FrameQueueWriter(queue: queue, shared: shared, sync: SyncController(clock: PlaybackClock(), shared: shared))
        sink = VideoFrameSink(writer: SeekLandingFilter(writer: writer), shared: shared)
        decoder.sink = sink
        let reports = reports
        worker = VideoDecodeWorker(
            decoder: decoder, packets: packets, sink: sink, shared: shared, highWater: highWater,
            onFailure: { _ in reports.failures.wrappingAdd(1, ordering: .relaxed) },
            onReset: { generation in reports.resets.withLock { $0.append(generation.rawValue) } }
        )
    }

    func frame(pts: Int64) throws -> VideoFrame {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &buffer)
        return try VideoFrame(
            pixelBuffer: #require(buffer),
            pts: MediaTime(value: pts, timescale: 30), duration: MediaTime(value: 1, timescale: 30),
            color: .bt709, geometry: .identity, generation: shared.currentGeneration.rawValue
        )
    }

    func feed(_ count: Int, generation: UInt32 = 1) {
        for _ in 0..<count {
            let pts = fed.wrappingAdd(1, ordering: .relaxed).oldValue
            let packet = Packet(
                trackIndex: 0, pts: MediaTime(value: pts, timescale: 30), dts: nil, duration: nil, isKeyframe: true,
                bytes: UnsafeRawBufferPointer(start: nil, count: 0), owner: self, generation: generation
            )
            _ = packets.ring.push(.packet(packet))
        }
        packets.consumerWakeup.signal()
    }

    func end(generation: UInt32 = 1) {
        _ = packets.ring.push(.end(Generation(generation)))
        packets.consumerWakeup.signal()
    }

    func start() {
        let thread = Thread { [self] in
            worker.run()
            exited.store(true, ordering: .releasing)
        }
        thread.name = "VideoDecodeWorkerTests"
        thread.start()
    }

    func stop() async {
        shared.stopping.store(true, ordering: .releasing)
        worker.wakeup.signal()
        try? await eventually { self.exited.load(ordering: .acquiring) }
    }
}
