import Benchmark
@_spi(Benchmark) import FlowEngine
import FlowMedia
import FlowModuleAPI

// The packet path around the modules' calls, on stubs: the Demux thread reading into a packet ring, and the decode
// threads taking packets from it (`PacketConsumerLoop`). Rings are sized for every packet, so no thread waits.
func packetWorkerBenchmarks() {
    // Demux thread per packet: read, stamp with the generation, and route into the track's ring below its readahead.
    Benchmark("DemuxWorker.read", configuration: hotPathConfiguration(.kilo)) { benchmark in
        let count = benchmark.scaledIterations.count
        let buffer = PacketBuffer(count: 4096)
        let queue = PacketQueue(capacity: count + 1)
        let worker = DemuxWorker(
            source: PacketSource(source: nil, demuxer: StubDemuxer(packet: buffer.packet())),
            shared: PlaybackAtomics(statistics: PlaybackStatistics()),
            queues: [queue], readahead: count + 1
        )
        benchmark.measure(keeping: worker, queue, buffer) {
            for _ in benchmark.scaledIterations {
                worker.step()
            }
        }
    }

    // Video decode thread per packet: generation sync, admission under the high water, and the call to `decode`.
    Benchmark("VideoDecodeWorker.packet", configuration: hotPathConfiguration(.kilo)) { benchmark in
        let shared = PlaybackAtomics(statistics: PlaybackStatistics())
        let buffer = PacketBuffer(count: 4096)
        let packets = filledQueue(buffer, count: benchmark.scaledIterations.count)
        let sync = SyncController(clock: PlaybackClock(), shared: shared)
        let writer = FrameQueueWriter(queue: FrameQueue(capacity: 16), shared: shared, sync: sync)
        let sink = VideoFrameSink(writer: SeekLandingFilter(writer: writer), shared: shared)
        let worker = VideoDecodeWorker(decoder: StubVideoDecoder(), packets: packets, sink: sink, shared: shared, highWater: 5)
        benchmark.measure(keeping: worker, packets, buffer) {
            for _ in benchmark.scaledIterations {
                worker.step()
            }
        }
    }

    // Audio decode thread per packet: the same loop, admitting under the PCM ring's high water.
    Benchmark("AudioDecodeWorker.packet", configuration: hotPathConfiguration(.kilo)) { benchmark in
        let shared = PlaybackAtomics(statistics: PlaybackStatistics())
        let buffer = PacketBuffer(count: 4096)
        let packets = filledQueue(buffer, count: benchmark.scaledIterations.count)
        let pcm = PCMBuffer(format: PCMFormat(sampleRate: 48_000, channelCount: 2), capacityFrames: 48_000, lowWaterFrames: 0)
        let worker = AudioDecodeWorker(decoder: StubAudioDecoder(), packets: packets, pcm: pcm, shared: shared, highWaterFrames: 24_000)
        benchmark.measure(keeping: worker, packets, buffer) {
            for _ in benchmark.scaledIterations {
                worker.step()
            }
        }
    }
}

/// `count` packets of the current generation.
private func filledQueue(_ buffer: PacketBuffer, count: Int) -> PacketQueue {
    let queue = PacketQueue(capacity: count + 1)
    for _ in 0..<count {
        _ = queue.push(.packet(buffer.packet()))
    }
    return queue
}

/// Returns the same packet forever.
private final class StubDemuxer: Demuxer {
    let tracks: [Track] = []
    let attachments: [Attachment] = []
    private let packet: Packet

    init(packet: Packet) {
        self.packet = packet
    }

    func setEnabledTracks(_ indices: Set<Int>) {}

    func readPacket() throws -> Packet? {
        packet
    }

    func seek(to time: MediaTime, mode: SeekMode) throws {}
}

private final class StubVideoDecoder: VideoDecoder {
    let outputFormat = VideoPixelFormat.nv12
    let outputIsNative = true
    let framesInFlight = 0
    let outputDelay = 0

    func decode(_ packet: Packet) throws {
        blackHole(packet.bytes.count)
    }

    func drain() throws {}
    func flush() {}
}

private final class StubAudioDecoder: AudioDecoder {
    func decode(_ packet: Packet) throws {
        blackHole(packet.bytes.count)
    }

    func drain() throws {}
    func flush() {}
}
