import FlowDiagnostics
import FlowMedia
public import FlowModuleAPI
import os
import Synchronization

/// The core's `PCMSink`: writes into the PCM ring under the Audio decode thread's generation, limited to full scale and
/// measuring loudness while `audio.normalize` is on. Holds no decoder, so the decoder may keep it.
// @unchecked: `generation`, `meter` and `limiter` belong to the Audio decode thread.
final class AudioPCMSink: PCMSink, @unchecked Sendable {
    let pcm: PCMBuffer
    private let shared: PlaybackAtomics
    private let meter: LoudnessMeter
    /// `nil` for passthrough bursts, which are neither limited nor measured.
    private let limiter: PeakLimiter?
    /// Set by the Audio decode thread before each generation's first write.
    var generation: Generation = 0 {
        didSet { limiter?.reset() }
    }

    /// - Parameter loudness: The media's; a sink for another output format continues it.
    init(pcm: PCMBuffer, shared: PlaybackAtomics, loudness: LoudnessHistory) {
        self.pcm = pcm
        self.shared = shared
        meter = LoudnessMeter(format: pcm.format, history: loudness)
        limiter = pcm.format.passthrough == nil ? PeakLimiter(format: pcm.format) : nil
    }

    var loudness: LoudnessHistory { meter.history }

    func write(_ samples: UnsafeBufferPointer<Float>, pts: MediaTime?) {
        let channels = pcm.format.channelCount
        let frames = samples.count / channels
        guard let limiter else {
            countOverflow(frames - pcm.write(samples, media: pts?.nanoseconds, generation: generation))
            return
        }
        let normalizing = shared.isNormalizing
        var media = pts?.nanoseconds
        var written = 0
        var completedBlock = false
        // Measures after limiting, so normalization's peak headroom holds for what plays; measures what reaches the
        // ring, including samples the renderer later trims before a generation's start.
        limiter.limit(samples) { chunk in
            let count = pcm.write(chunk, media: media, generation: generation)
            // Later chunks continue the run.
            media = nil
            written += count
            if count > 0, normalizing, meter.measure(UnsafeBufferPointer(rebasing: chunk[0..<(count * channels)])) {
                completedBlock = true
            }
            return count * channels == chunk.count
        }
        countOverflow(frames - written)
        if completedBlock, let gain = meter.gain {
            shared.loudnessGainBits.store(gain.bitPattern, ordering: .relaxed)
        }
    }

    private func countOverflow(_ dropped: Int) {
        if dropped > 0 {
            // Headroom covers one packet beyond the high water; anything more is dropped rather than blocking.
            shared.statistics.audioOverflowFrames.wrappingAdd(UInt64(dropped), ordering: .relaxed)
        }
    }
}

/// Audio decode thread: decodes into the PCM ring while it holds less than the high water, then sleeps until the Audio
/// render thread drains it to the ring's low water, so it decodes in bursts.
///
/// A decoder error is fatal: reported once, then every generation's audio ends at once (playback goes on on host time)
/// until the control plane installs another decoder with `resume(with:)`.
// @unchecked: `decoder` and the private state belong to the Audio decode thread while it runs; the control plane
// replaces `decoder` only after `halt()` + join.
@_spi(Benchmark) public final class AudioDecodeWorker: PacketStage, @unchecked Sendable {
    private(set) var decoder: any AudioDecoder
    private(set) var sink: AudioPCMSink
    private let shared: PlaybackAtomics
    private let loop: PacketConsumerLoop<AudioDecodeWorker>
    private var endPending: Generation?
    private var refill: Refill

    private var pcm: PCMBuffer { sink.pcm }

    /// - Parameter highWaterFrames: `EngineConfiguration.audioHighWater` in frames; above the PCM ring's low water.
    init(
        decoder: any AudioDecoder,
        packets: PacketQueue,
        sink: AudioPCMSink,
        shared: PlaybackAtomics,
        highWaterFrames: Int,
        onFailure: @escaping @Sendable (any Error) -> Void
    ) {
        self.decoder = decoder
        self.sink = sink
        self.shared = shared
        loop = PacketConsumerLoop(packets: packets, shared: shared, resetsFirst: false, onFailure: onFailure)
        sink.generation = loop.generation
        refill = Refill(low: sink.pcm.lowWaterFrames, high: highWaterFrames)
    }

    /// For Benchmarks: decodes `packets` into `pcm`; reports nothing.
    public convenience init(decoder: any AudioDecoder, packets: PacketQueue, pcm: PCMBuffer, shared: PlaybackAtomics, highWaterFrames: Int) {
        let sink = AudioPCMSink(pcm: pcm, shared: shared, loudness: LoudnessHistory())
        self.init(decoder: decoder, packets: packets, sink: sink, shared: shared, highWaterFrames: highWaterFrames, onFailure: { _ in })
    }

    var packets: PacketQueue { loop.packets }
    var wakeup: Wakeup { loop.wakeup }

    /// One turn of `run`, e.g. one packet decoded.
    public func step() {
        loop.step(self)
    }

    /// Control plane. Makes `run` return (e.g. to replace the decoder); `resume` before running again.
    func halt() {
        loop.halt()
    }

    /// Control plane, after `halt()` + join. With a decoder, decodes again from the next generation; without one,
    /// audio stays ended while packets are still drained.
    func resume(with decoder: (any AudioDecoder)?) {
        if let decoder {
            self.decoder = decoder
            loop.failed = false
        }
        loop.resume()
    }

    /// Control plane, after `halt()` + join, before `resume`: writes into `sink` (another PCM format) from now on.
    /// Without `decoder`, audio stays ended as after a failure.
    func replace(sink: AudioPCMSink, decoder: (any AudioDecoder)?, highWaterFrames: Int) {
        self.sink = sink
        sink.generation = loop.generation
        refill = Refill(low: sink.pcm.lowWaterFrames, high: highWaterFrames)
        if let decoder {
            self.decoder = decoder
            loop.failed = false
            endPending = nil
        } else {
            loop.failed = true
            endPending = loop.generation
        }
    }

    /// Control plane, after `halt()` + join: audio stays ended, as after a failure, until a decoder comes.
    func dropDecoder() {
        loop.failed = true
        endPending = loop.generation
    }

    func run() {
        loop.run(self)
    }

    // MARK: PacketStage

    func reset(to seek: SeekEpoch, first: Bool) {
        decoder.flush()
        sink.generation = seek.generation
        // Without a working decoder the new generation ends at once, so the clock runs on host time.
        endPending = loop.failed ? seek.generation : nil
        refill.reset()
    }

    /// Below the high water while refilling, or at or below the low water to start a refill; after a failure packets are
    /// still drained, so a stuck audio ring cannot stall the Demux thread. Not while an end mark waits.
    func admitsPackets() -> Bool {
        endPending == nil && (loop.failed || refill.admits(level: pcm.bufferedFrames))
    }

    func decode(_ packet: Packet) throws {
        FlowSignpost.begin(FlowSignpost.audioDecode)
        defer { FlowSignpost.end(FlowSignpost.audioDecode) }
        try decoder.decode(packet)
    }

    func drain(_ generation: Generation) throws {
        try decoder.drain()
    }

    func didDrain(_ generation: Generation) {
        endPending = generation
    }

    /// Writes the generation's end mark once the mark ring has room.
    func work() -> Bool {
        guard let end = endPending, pcm.writeEnd(generation: end) else { return false }
        endPending = nil
        shared.audioDecodeEnded.set(end)
        return true
    }

    var hasWork: Bool { endPending != nil && pcm.hasMarkSpace }

    func recover(from error: any Error) -> Bool { false }

    // Cold: keeps the error path out of the per-packet loop.
    @inline(never)
    func didFail(_ error: any Error) {
        FlowLog.audio.failure(.error, "audio decode failed", error)
        endPending = loop.generation
    }
}
