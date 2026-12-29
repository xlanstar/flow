import FlowDiagnostics
import FlowMedia
public import FlowModuleAPI
import os
import Synchronization

/// The core's `FrameSink`: drops frames of older generations and writes the rest to `writer`.
@_spi(Benchmark) public final class VideoFrameSink<Writer: VideoFrameWriter>: FrameSink, Sendable {
    let writer: Writer
    private let shared: PlaybackAtomics

    public init(writer: Writer, shared: PlaybackAtomics) {
        self.writer = writer
        self.shared = shared
    }

    // Decoders call through `any FrameSink`, which reaches only the generic entry; it checks `Writer` and jumps to the
    // decode path's specialization, without or with a Frame Graph.
    @_specialize(exported: false, where Writer == SeekLandingFilter<FrameQueueWriter>)
    @_specialize(exported: false, where Writer == RootFrameQueue)
    public func push(_ frame: VideoFrame) {
        let seek = shared.seek
        guard Generation(frame.generation) == seek.generation else {
            // Left the decoder without reaching the queue, which may reopen the high water.
            writer.wakeProducer()
            return
        }
        writer.push(frame, seek: seek)
    }

    /// Decode thread, after `drain`: ends the generation.
    func finish(generation: Generation) {
        writer.finish(generation)
    }

    /// Decode thread, on a generation change.
    func reset() {
        writer.reset()
    }

    @_specialize(exported: false, where Writer == SeekLandingFilter<FrameQueueWriter>)
    @_specialize(exported: false, where Writer == RootFrameQueue)
    public func framesInFlightDidDecrease() {
        // Above the low water the decode thread resumes only after the Render thread takes frames (a frame held for
        // reordering would otherwise wake it for nothing).
        writer.wakeProducerIfLow()
    }
}

/// Video decode thread: feeds packets to the decoder while frames queued plus frames inside the decoder are below the
/// high water, so asynchronous decoders cannot grow their surface pool past it. After reaching it, waits until the level
/// falls to the queue's low water and refills in one burst, so the thread and the decoder wake once per burst, not per
/// frame.
///
/// `Writer`: without a Frame Graph, frames go through the landing straight to the `FrameQueue`
/// (`SeekLandingFilter<FrameQueueWriter>`); with one, to its `RootFrameQueue`.
// @unchecked: `decoder` and the private state belong to the Video decode thread while it runs; the control plane
// replaces `decoder` only after `halt()` + join.
@_spi(Benchmark) public final class VideoDecodeWorker<Writer: VideoFrameWriter>: PacketStage, @unchecked Sendable {
    public typealias Sink = VideoFrameSink<Writer>

    var decoder: any VideoDecoder
    let sink: Sink
    private let shared: PlaybackAtomics
    private let loop: PacketConsumerLoop<VideoDecodeWorker>
    private let onReset: @Sendable (Generation) -> Void
    /// The decoder asked for a reset in this generation; packets wait for the seek that starts the next one.
    private var resetPending = false
    private var refill: Refill

    /// - Parameters:
    ///   - highWater: `EngineConfiguration.videoFrameHighWater`; above the queue's low water.
    ///   - onFailure: The decoder cannot go on; called once, then the thread idles until `halt()`.
    ///   - onReset: `VideoDecoderError.resetRequired` in the given generation; the thread waits for the next one.
    init(
        decoder: any VideoDecoder,
        packets: PacketQueue,
        sink: Sink,
        shared: PlaybackAtomics,
        highWater: Int,
        onFailure: @escaping @Sendable (any Error) -> Void,
        onReset: @escaping @Sendable (Generation) -> Void
    ) {
        self.decoder = decoder
        self.sink = sink
        self.shared = shared
        loop = PacketConsumerLoop(packets: packets, shared: shared, resetsFirst: false, onFailure: onFailure)
        refill = Refill(low: sink.writer.lowWater, high: highWater)
        self.onReset = onReset
    }

    /// For Benchmarks: decodes `packets` into `sink`; reports nothing.
    public convenience init(
        decoder: any VideoDecoder,
        packets: PacketQueue,
        sink: Sink,
        shared: PlaybackAtomics,
        highWater: Int
    ) {
        self.init(decoder: decoder, packets: packets, sink: sink, shared: shared, highWater: highWater, onFailure: { _ in }, onReset: { _ in })
    }

    var packets: PacketQueue { loop.packets }
    var wakeup: Wakeup { loop.wakeup }

    /// One turn of `run`, e.g. one packet decoded.
    // Exported: Benchmarks call the decode path's specialization directly, as before the worker was generic.
    @_specialize(exported: true, where Writer == SeekLandingFilter<FrameQueueWriter>)
    public func step() {
        loop.step(self)
    }

    /// Control plane. Makes `run` return (e.g. to replace the decoder); `resume()` before running again.
    func halt() {
        loop.halt()
    }

    func resume() {
        loop.failed = false
        resetPending = false
        refill.reset()
        loop.resume()
    }

    // Reached through `VideoDecodeWorkerControl`'s generic entry; it checks `Writer` and jumps to the specialization, so
    // the loop runs specialized.
    @_specialize(exported: false, where Writer == SeekLandingFilter<FrameQueueWriter>)
    @_specialize(exported: false, where Writer == RootFrameQueue)
    func run() {
        loop.run(self)
    }

    /// What its decoders write to.
    var frameSink: any FrameSink { sink }

    // MARK: PacketStage

    func reset(to seek: SeekEpoch, first: Bool) {
        decoder.flush()
        sink.reset()
        resetPending = false
        refill.reset()
    }

    /// While working: frames queued plus frames inside the decoder are below the high water during a refill, which
    /// starts once the queue is at or below its low water; or the queue is empty. Updates `refill`.
    ///
    /// The low water counts queued frames only: a decoder may hold frames until it gets more packets (VideoToolbox
    /// temporal processing), so counting those could keep it waiting until the queue runs dry.
    /// The empty-queue rule guarantees progress: with nothing queued the Render thread cannot free a slot, so waiting
    /// could deadlock. Any queued frame is eventually taken while playing; while paused one queued frame is all the display
    /// needs.
    func admitsPackets() -> Bool {
        guard !loop.failed, !resetPending else { return false }
        // In flight first: a decoder pushes a frame before uncounting it, so a frame is never missed by both reads.
        let inFlight = decoder.framesInFlight
        let queued = sink.writer.count
        // Not short-circuited: `refill` follows every level, an empty queue included.
        let refilling = refill.admits(level: queued, pending: inFlight)
        return queued == 0 || refilling
    }

    func decode(_ packet: Packet) throws {
        FlowSignpost.begin(FlowSignpost.videoDecode)
        defer { FlowSignpost.end(FlowSignpost.videoDecode) }
        try decoder.decode(packet)
    }

    func drain(_ generation: Generation) throws {
        FlowSignpost.begin(FlowSignpost.videoDecode)
        defer { FlowSignpost.end(FlowSignpost.videoDecode) }
        try decoder.drain()
    }

    func didDrain(_ generation: Generation) {
        // The reset's seek decodes the rest again.
        guard !resetPending else { return }
        sink.finish(generation: generation)
    }

    func work() -> Bool { false }

    var hasWork: Bool { false }

    // Cold: keeps the error path out of the per-packet loop.
    /// docs/architecture/engine.md#decoding: a reset keeps the decoder; any other error switches to the next one.
    @inline(never)
    func recover(from error: any Error) -> Bool {
        guard let error = error as? VideoDecoderError, error == .resetRequired else { return false }
        FlowLog.decode.publish(.default, "video decoder reset; waiting for the seek")
        resetPending = true
        onReset(loop.generation)
        return true
    }

    // Cold: keeps the error path out of the per-packet loop.
    @inline(never)
    func didFail(_ error: any Error) {
        FlowLog.decode.failure(.error, "video decode failed", error)
    }
}

/// The control plane's view of a `VideoDecodeWorker` of either writer.
protocol VideoDecodeWorkerControl: AnyObject, Sendable {
    /// Replace only after `halt()` and joining the thread.
    var decoder: any VideoDecoder { get set }
    var frameSink: any FrameSink { get }
    var packets: PacketQueue { get }
    var wakeup: Wakeup { get }
    func run()
    func halt()
    func resume()
}

extension VideoDecodeWorker: VideoDecodeWorkerControl {}
