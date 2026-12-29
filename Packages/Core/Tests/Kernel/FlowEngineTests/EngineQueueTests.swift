@_spi(Benchmark) @testable import FlowEngine
import CoreVideo
import FlowMedia
import FlowModuleAPI
import Foundation
import Synchronization
import Testing

struct SampleRingTests {
    @Test func wrapsAroundAndSkips() {
        let ring = SampleRing(capacity: 8)
        let first: [Float] = [1, 2, 3, 4, 5, 6]
        #expect(first.withUnsafeBufferPointer { ring.write($0) } == 6)
        var out = [Float](repeating: 0, count: 4)
        #expect(out.withUnsafeMutableBufferPointer { ring.read(into: $0) } == 4)
        #expect(out == [1, 2, 3, 4])
        let second: [Float] = [7, 8, 9, 10, 11, 12, 13]
        #expect(second.withUnsafeBufferPointer { ring.write($0) } == 6)
        #expect(ring.skip(3) == 3)
        var rest = [Float](repeating: 0, count: 8)
        #expect(rest.withUnsafeMutableBufferPointer { ring.read(into: $0) } == 5)
        #expect(Array(rest.prefix(5)) == [8, 9, 10, 11, 12])
        #expect(ring.readPosition == ring.writePosition)
    }

    @Test(.timeLimit(.minutes(1)))
    func streamsSamplesAcrossThreads() async {
        let ring = SampleRing(capacity: 1024)
        let total = 2_000_000
        let mismatches = ManagedCounter()
        async let producer: Void = onThread("producer") {
            var chunk = [Float](repeating: 0, count: 300)
            var next = 0
            while next < total {
                let n = min(chunk.count, total - next)
                for index in 0..<n { chunk[index] = Float(next + index) }
                let written = chunk.withUnsafeBufferPointer { ring.write(UnsafeBufferPointer(rebasing: $0[0..<n])) }
                next += written
            }
        }
        async let consumer: Void = onThread("consumer") {
            var buffer = [Float](repeating: 0, count: 257)
            var expected = 0
            while expected < total {
                let read = buffer.withUnsafeMutableBufferPointer { ring.read(into: $0) }
                for index in 0..<read where buffer[index] != Float(expected + index) { mismatches.increment() }
                expected += read
            }
        }
        _ = await (producer, consumer)
        #expect(mismatches.value == 0)
    }
}

struct GenerationTests {
    @Test func ordersAcrossWraparound() {
        let last = Generation(.max)
        #expect(last.isOlder(than: 0))
        #expect(last.isOlder(than: last.next))
        #expect(!Generation(0).isOlder(than: last))
        #expect(!Generation(5).isOlder(than: 5))
    }

    /// A thread never pairs a generation with another seek's target or mode.
    @Test(.timeLimit(.minutes(1)))
    func seekIsPublishedAtOnce() async {
        let shared = PlaybackAtomics(statistics: PlaybackStatistics())
        let mismatches = ManagedCounter()
        let done = Synchronization.Atomic<Bool>(false)
        async let reader: Void = onThread("reader") {
            while !done.load(ordering: .acquiring) {
                let seek = shared.seek
                let expected = Int64(seek.generation.rawValue) * 1000
                if seek.generation != 1, seek.target != expected || seek.landing != Self.landing(seek.generation.rawValue) {
                    mismatches.increment()
                }
            }
        }
        async let writer: Void = onThread("writer") {
            for _ in 0..<200_000 {
                let next = shared.currentGeneration.next.rawValue
                _ = shared.beginGeneration(seekingTo: Int64(next) * 1000, landing: Self.landing(next))
            }
            done.store(true, ordering: .releasing)
        }
        _ = await (reader, writer)
        #expect(mismatches.value == 0)
    }

    /// Every landing in turn, so each round trips through the packed word.
    private static func landing(_ generation: UInt32) -> SeekLanding {
        [.keyframe, .exact, .frameBefore, .frameAfter][Int(generation % 4)]
    }
}

/// docs/architecture/engine.md#frame-stepping: forward frame steps requested and done, per generation.
struct FrameStepsTests {
    let shared = PlaybackAtomics(statistics: PlaybackStatistics())

    @Test func atMostTwoWaitBeyondThoseDone() {
        for _ in 0..<5 { shared.frameSteps.request(in: 1) }
        #expect(shared.frameSteps.pending(in: 1) == 2)
        #expect(shared.frameSteps.isPending(after: 0, in: 1) == true)
        shared.frameSteps.didStep(1, in: 1)
        #expect(shared.frameSteps.pending(in: 1) == 1)
        shared.frameSteps.request(in: 1)
        shared.frameSteps.request(in: 1)
        #expect(shared.frameSteps.pending(in: 1) == 2, "One in progress and one more")
        shared.frameSteps.didStep(3, in: 1)
        #expect(shared.frameSteps.isPending(after: 3, in: 1) == false)
        #expect(shared.frameSteps.done(in: 1) == 3)
    }

    @Test func cancelDropsThoseNotTaken() {
        shared.frameSteps.request(in: 1)
        shared.frameSteps.request(in: 1)
        shared.frameSteps.didStep(1, in: 1)
        #expect(shared.frameSteps.cancel(in: 1) == 2, "Those requested before")
        #expect(shared.frameSteps.pending(in: 1) == 0)
        #expect(shared.frameSteps.isPending(after: 1, in: 1) == false)
        // The Render thread finished one more after the cancel read its count: none pending, and the next request steps once.
        shared.frameSteps.didStep(2, in: 1)
        #expect(shared.frameSteps.pending(in: 1) == 0)
        #expect(shared.frameSteps.done(in: 1) == 2, "All requested before the cancel are done")
        shared.frameSteps.request(in: 1)
        #expect(shared.frameSteps.pending(in: 1) == 1)
        #expect(shared.frameSteps.isPending(after: 2, in: 1) == true)
    }

    @Test func aNewGenerationStartsWithNone() {
        shared.frameSteps.request(in: 1)
        shared.frameSteps.didStep(1, in: 1)
        shared.frameSteps.request(in: 1)
        #expect(shared.frameSteps.pending(in: 2) == 0, "A seek cancels them")
        #expect(shared.frameSteps.isPending(after: 0, in: 2) == false)
        #expect(shared.frameSteps.done(in: 2) == 0)
        shared.frameSteps.request(in: 2)
        #expect(shared.frameSteps.pending(in: 2) == 1)
        #expect(shared.frameSteps.isPending(after: 0, in: 2) == true)
    }

    @Test func countsWrapAround() {
        shared.frameSteps.didStep(.max, in: 1)
        shared.frameSteps.request(in: 1)
        #expect(shared.frameSteps.pending(in: 1) == 1)
        #expect(shared.frameSteps.isPending(after: .max, in: 1) == true)
        shared.frameSteps.didStep(0, in: 1)
        #expect(shared.frameSteps.isPending(after: 0, in: 1) == false)
    }
}

struct FrameQueueTests {
    @Test func dropsOnlyOlderGenerations() throws {
        let queue = FrameQueue(capacity: 8)
        let buffer = try makePixelBuffer()
        for (generation, pts) in [(1, 0), (1, 1), (2, 5), (3, 9)] {
            #expect(queue.push(frame(buffer, pts: pts, generation: UInt32(generation))))
        }
        #expect(queue.dropStale(current: 2) == 2)
        #expect(queue.peek()?.generation == 2)
        // A newer generation than the consumer knows stays queued.
        #expect(queue.dropStale(current: 2) == 0)
        #expect(queue.count == 2)
    }

    @Test func dropsOlderGenerationsAcrossWraparound() throws {
        let queue = FrameQueue(capacity: 8)
        let buffer = try makePixelBuffer()
        #expect(queue.push(frame(buffer, pts: 0, generation: .max)))
        #expect(queue.push(frame(buffer, pts: 1, generation: 0)))
        #expect(queue.dropStale(current: 0) == 1)
        #expect(queue.peek()?.generation == 0)
    }
}

/// Queues wake the other side only on the transitions it can wait for (docs/architecture/engine.md#batched-wakeups).
@Suite(.timeLimit(.minutes(1)))
struct QueueWakeupTests {
    @Test func packetPushWakesConsumerWhenRingWasEmpty() async throws {
        let consumer = Wakeup()
        let queue = PacketQueue(trackIndex: 0, capacity: 8, lowWater: 0, consumerWakeup: consumer, producerWakeup: Wakeup())
        let sleeper = Sleeper(on: consumer) { !queue.ring.isEmpty }
        try await sleeper.asleep()
        #expect(queue.push(.end(1)))
        #expect(!consumer.hasWaiter)
        try await sleeper.finish()
    }

    /// A consumer with packets queued waits for room downstream; whoever frees it wakes the consumer.
    @Test func packetPushDoesNotWakeConsumerOfNonEmptyRing() async throws {
        let consumer = Wakeup()
        let queue = PacketQueue(trackIndex: 0, capacity: 8, lowWater: 0, consumerWakeup: consumer, producerWakeup: Wakeup())
        #expect(queue.push(.end(1)))
        let sleeper = Sleeper(on: consumer) { false }
        try await sleeper.asleep()
        #expect(queue.push(.end(1)))
        #expect(consumer.hasWaiter)
        try await sleeper.finish()
    }

    @Test func packetPopWakesProducerAtLowWater() async throws {
        let producer = Wakeup()
        let queue = PacketQueue(trackIndex: 0, capacity: 8, lowWater: 2, consumerWakeup: Wakeup(), producerWakeup: producer)
        for _ in 0..<5 { #expect(queue.push(.end(1))) }
        let sleeper = Sleeper(on: producer) { queue.ring.count <= 2 }
        try await sleeper.asleep()
        _ = queue.pop()
        _ = queue.pop()
        #expect(producer.hasWaiter, "Above the low water")
        _ = queue.pop()
        #expect(!producer.hasWaiter, "At the low water")
        try await sleeper.finish()
    }

    /// The Demux thread waits on a full ring of one track while another may run dry: room in it must wake it at once.
    @Test func packetPopWakesProducerOfFullRing() async throws {
        let producer = Wakeup()
        let queue = PacketQueue(trackIndex: 0, capacity: 8, lowWater: 2, consumerWakeup: Wakeup(), producerWakeup: producer)
        for _ in 0..<8 { #expect(queue.push(.end(1))) }
        let sleeper = Sleeper(on: producer) { queue.ring.count < 8 }
        try await sleeper.asleep()
        _ = queue.pop()
        #expect(!producer.hasWaiter, "Room in a full ring")
        try await sleeper.finish()
    }

    @Test func framePopWakesProducerAtLowWater() async throws {
        let producer = Wakeup()
        let queue = FrameQueue(capacity: 8, lowWater: 2, producerWakeup: producer)
        let buffer = try makePixelBuffer()
        for pts in 0..<5 { #expect(queue.push(frame(buffer, pts: pts, generation: 1))) }
        let sleeper = Sleeper(on: producer) { queue.count <= 2 }
        try await sleeper.asleep()
        _ = queue.pop()
        _ = queue.pop()
        #expect(producer.hasWaiter, "Above the low water")
        _ = queue.pop()
        #expect(!producer.hasWaiter, "At the low water")
        try await sleeper.finish()
    }

    /// With a Frame Graph its task fills the queue: at the high water it suspends until a take reaches the low water.
    @Test func framePopResumesFrameGraphTaskAtLowWater() async throws {
        let queue = FrameQueue(capacity: 8, lowWater: 2)
        let buffer = try makePixelBuffer()
        await queue.waitForRefill(highWater: 5, lowWater: 2)
        for pts in 0..<5 { #expect(queue.push(frame(buffer, pts: pts, generation: 1))) }
        let refill = Task { await queue.waitForRefill(highWater: 5, lowWater: 2) }
        try await eventually { queue.frameGraphWakeup.hasWaiter }
        _ = queue.pop()
        _ = queue.pop()
        #expect(queue.frameGraphWakeup.hasWaiter, "Above the low water")
        _ = queue.pop()
        await refill.value
        #expect(!queue.frameGraphWakeup.hasWaiter)
    }

    /// docs/architecture/rendering.md#frame-graph: the read-ahead's own low water, above the decoder's, wakes the task; the
    /// decoder's applies again once it writes.
    @Test func frameGraphTaskRefillsAtItsOwnLowWater() async throws {
        let producer = Wakeup()
        let queue = FrameQueue(capacity: 8, lowWater: 2, producerWakeup: producer, decoderWrites: false)
        let buffer = try makePixelBuffer()
        for pts in 0..<7 { #expect(queue.push(frame(buffer, pts: pts, generation: 1))) }
        let refill = Task { await queue.waitForRefill(highWater: 7, lowWater: 4) }
        try await eventually { queue.frameGraphWakeup.hasWaiter }
        _ = queue.pop()
        _ = queue.pop()
        #expect(queue.frameGraphWakeup.hasWaiter, "Above its low water")
        _ = queue.pop()
        await refill.value

        queue.setDecoderWrites(true)
        let sleeper = Sleeper(on: producer) { queue.count <= 2 }
        try await sleeper.asleep()
        _ = queue.pop()
        #expect(producer.hasWaiter, "Above the decoder's low water")
        _ = queue.pop()
        #expect(!producer.hasWaiter)
        try await sleeper.finish()
    }

    @Test func cancellingFrameGraphTaskEndsItsWait() async throws {
        let queue = FrameQueue(capacity: 8, lowWater: 2)
        let buffer = try makePixelBuffer()
        for pts in 0..<5 { #expect(queue.push(frame(buffer, pts: pts, generation: 1))) }
        let refill = Task { await queue.waitForRefill(highWater: 5, lowWater: 2) }
        try await eventually { queue.frameGraphWakeup.hasWaiter }
        refill.cancel()
        await refill.value
        #expect(queue.count == 5)
    }

    @Test func droppingStaleFramesWakesProducerAtLowWater() async throws {
        let producer = Wakeup()
        let queue = FrameQueue(capacity: 8, lowWater: 2, producerWakeup: producer)
        let buffer = try makePixelBuffer()
        for (pts, generation) in [(0, 1), (1, 1), (2, 1), (9, 2)] {
            #expect(queue.push(frame(buffer, pts: pts, generation: UInt32(generation))))
        }
        let sleeper = Sleeper(on: producer) { queue.count <= 2 }
        try await sleeper.asleep()
        #expect(queue.dropStale(current: 2) == 3)
        #expect(!producer.hasWaiter)
        try await sleeper.finish()
    }

    @Test func readingAndSkippingPCMWakeProducerAtLowWater() async throws {
        let producer = Wakeup()
        let pcm = PCMBuffer(format: PCMFormat(sampleRate: 1000, channelCount: 2), capacityFrames: 64, lowWaterFrames: 8, producerWakeup: producer)
        let samples = [Float](repeating: 1, count: 20 * 2)
        #expect(samples.withUnsafeBufferPointer { pcm.write($0, media: 0, generation: 1) } == 20)
        let sleeper = Sleeper(on: producer) { pcm.bufferedFrames <= 8 }
        try await sleeper.asleep()
        pcm.skip(frames: 10)
        #expect(producer.hasWaiter, "Above the low water")
        var out = [Float](repeating: 0, count: 2 * 2)
        out.withUnsafeMutableBufferPointer { pcm.read(into: $0.baseAddress!, frames: 2) } // swiftlint:disable:this force_unwrapping - Non-empty array.
        #expect(!producer.hasWaiter, "At the low water")
        try await sleeper.finish()
    }

    /// The producer waits for mark space at any level to write an end mark.
    @Test func freeingMarksWakesProducer() async throws {
        let producer = Wakeup()
        let pcm = PCMBuffer(format: PCMFormat(sampleRate: 1000, channelCount: 1), capacityFrames: 1024, lowWaterFrames: 0, producerWakeup: producer)
        let sample: [Float] = [1]
        // One run per generation until the marks run out.
        var generation: Generation = 1
        while pcm.hasMarkSpace {
            #expect(sample.withUnsafeBufferPointer { pcm.write($0, media: nil, generation: generation) } == 1)
            generation = generation.next
        }
        let sleeper = Sleeper(on: producer) { pcm.hasMarkSpace }
        try await sleeper.asleep()
        pcm.skip(frames: 1)
        #expect(producer.hasWaiter, "Above the low water")
        _ = pcm.segment()
        #expect(!producer.hasWaiter)
        try await sleeper.finish()
    }
}

/// docs/architecture/rendering.md#frame-graph: the root queue between the Video decode thread and the first segment.
struct RootFrameQueueTests {
    let producer = Wakeup()
    let shared = PlaybackAtomics(statistics: PlaybackStatistics())
    let spec = StreamSpec(size: PixelSize(width: 64, height: 36), pixelFormat: .nv12, color: .bt709, geometry: .identity)
    let root: RootFrameQueue
    let buffer: CVPixelBuffer

    init() throws {
        root = RootFrameQueue(spec: spec, capacity: 8, lowWater: 2, producerWakeup: producer, shared: shared)
        buffer = try makePixelBuffer()
    }

    /// Frames of older generations are dropped, those of the started one returned until the decoder ends it and they
    /// are all taken.
    @Test func returnsTheStartedGenerationUntilItsEnd() async throws {
        for (pts, generation) in [(0, 1), (1, 1), (5, 2), (6, 2)] {
            root.push(frame(buffer, pts: pts, generation: UInt32(generation)), seek: SeekEpoch.initial)
        }
        root.finish(2)
        root.start(2, spec: spec)
        #expect(try await root.next()?.pts == MediaTime(value: 5, timescale: 30))
        #expect(try await root.next()?.pts == MediaTime(value: 6, timescale: 30))
        #expect(try await root.next() == nil)
    }

    /// A pull waits for the decoder; a frame of a newer generation means the stage is behind a seek.
    @Test func waitsForFramesAndStopsAtANewerGeneration() async throws {
        let root = root
        root.start(1, spec: spec)
        let pull = Task { try await root.next() }
        try await Task.sleep(for: .milliseconds(5))
        root.push(frame(buffer, pts: 3, generation: 1), seek: SeekEpoch.initial)
        #expect(try await pull.value?.pts == MediaTime(value: 3, timescale: 30))
        root.push(frame(buffer, pts: 0, generation: 2), seek: SeekEpoch.initial)
        await #expect(throws: CancellationError.self) { try await root.next() }
    }

    @Test func cancellingAWaitingPullThrows() async throws {
        let root = root
        root.start(1, spec: spec)
        let pull = Task { try await root.next() }
        try await Task.sleep(for: .milliseconds(5))
        pull.cancel()
        await #expect(throws: CancellationError.self) { try await pull.value }
    }

    /// After a decoder fallback with another output, the chain built for the old one gets none of its frames.
    @Test func endsAPullWhenTheSpecChanges() async throws {
        let root = root
        root.start(1, spec: spec)
        root.push(frame(buffer, pts: 0, generation: 1), seek: SeekEpoch.initial)
        #expect(try await root.next() != nil)
        let pull = Task { try await root.next() }
        try await Task.sleep(for: .milliseconds(5))
        var p010 = spec
        p010.pixelFormat = .p010
        root.setSpec(p010)
        await #expect(throws: CancellationError.self) { try await pull.value }
        root.push(frame(buffer, pts: 1, generation: 1), seek: SeekEpoch.initial)
        await #expect(throws: CancellationError.self) { try await root.next() }
        root.start(1, spec: p010)
        #expect(try await root.next() != nil, "A chain built for the new spec")
    }

    /// Pulling down to the low water wakes the Video decode thread to refill, as taking from the `FrameQueue` does.
    @Test func pullingToTheLowWaterWakesTheDecodeThread() async throws {
        for pts in 0..<5 { root.push(frame(buffer, pts: pts, generation: 1), seek: SeekEpoch.initial) }
        let root = root
        let sleeper = Sleeper(on: producer) { root.count <= 2 }
        try await sleeper.asleep()
        root.start(1, spec: spec)
        _ = try await root.next()
        _ = try await root.next()
        #expect(producer.hasWaiter, "Above the low water")
        _ = try await root.next()
        #expect(!producer.hasWaiter, "At the low water")
        try await sleeper.finish()
    }
}

// MARK: Helpers

/// A thread asleep on `wakeup` until `ready` holds, like a data-plane thread waiting for work.
///
/// Signaling clears `Wakeup.hasWaiter` at once, and a woken thread whose `ready` holds does not set it again, so tests
/// check wakeups without waiting; `hasWaiter` staying set means no signal came.
private final class Sleeper: Sendable {
    private let wakeup: Wakeup
    private let done = Synchronization.Atomic<Bool>(false)
    private let exited = Synchronization.Atomic<Bool>(false)

    init(on wakeup: Wakeup, until ready: @escaping @Sendable () -> Bool) {
        self.wakeup = wakeup
        let thread = Thread { [self] in
            wakeup.wait { done.load(ordering: .acquiring) || ready() }
            exited.store(true, ordering: .releasing)
        }
        thread.name = "Sleeper"
        thread.start()
    }

    /// Returns once the thread sleeps.
    func asleep() async throws {
        try await eventually { wakeup.hasWaiter }
    }

    func finish() async throws {
        done.store(true, ordering: .releasing)
        wakeup.signal()
        try await eventually { exited.load(ordering: .acquiring) }
    }
}

/// Runs `body` on a dedicated `Thread`, as the data plane does, and returns when it finishes.
private func onThread(_ name: String, _ body: @escaping @Sendable () -> Void) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        let thread = Thread {
            body()
            continuation.resume()
        }
        thread.name = name
        thread.start()
    }
}

/// Counter shared across test threads.
private final class ManagedCounter: Sendable {
    private let storage = Synchronization.Atomic<Int>(0)
    func increment() { storage.wrappingAdd(1, ordering: .relaxed) }
    var value: Int { storage.load(ordering: .relaxed) }
}

private func makePixelBuffer(width: Int = 64, height: Int = 36, format: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) throws -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
    let status = CVPixelBufferCreate(nil, width, height, format, attributes, &buffer)
    return try #require(status == kCVReturnSuccess ? buffer : nil)
}

private func frame(_ buffer: CVPixelBuffer, pts: Int, generation: UInt32, timescale: Int32 = 30) -> VideoFrame {
    VideoFrame(
        pixelBuffer: buffer,
        pts: MediaTime(value: Int64(pts), timescale: timescale),
        duration: MediaTime(value: 1, timescale: timescale),
        color: .bt709,
        geometry: .identity,
        generation: generation
    )
}
