import FlowComponents
import FlowGraph
import FlowMedia
import FlowModuleAPI

/// A video path from `VideoPathFactory`, not running yet: the decode worker, and the Frame Graph it writes into if any.
/// A class: a struct of these would add value witnesses to the binary.
final class VideoPath: Sendable {
    let worker: any VideoDecodeWorkerControl
    /// The decoders tried, the current one chosen.
    let decoders: ComponentSelector
    /// The layouts its decoders may output: the first segment's, or without a Frame Graph the display's.
    let accepted: Set<VideoPixelFormat>
    /// `VideoFrameBudget.decoderHeldFrames` of its plan.
    let heldFrames: Int
    /// `nil` without a Frame Graph: the worker writes through the seek's landing into the `FrameQueue`.
    let frameGraph: FrameGraphStage?
    /// Entries left out because no decoder outputs what their segment takes, with why.
    let undecodable: [Int: String]

    init(
        worker: any VideoDecodeWorkerControl,
        decoders: ComponentSelector,
        accepted: Set<VideoPixelFormat>,
        heldFrames: Int,
        frameGraph: FrameGraphStage?,
        undecodable: [Int: String]
    ) {
        self.worker = worker
        self.decoders = decoders
        self.accepted = accepted
        self.heldFrames = heldFrames
        self.frameGraph = frameGraph
        self.undecodable = undecodable
    }
}

/// Makes the video path between a track's packets and its `FrameQueue` (docs/architecture/rendering.md#frame-graph): the
/// decode worker writing through the seek's landing into the queue, or into a Frame Graph's root queue with the Frame
/// Graph on it. At load, and when `render.frame-nodes` needs another decoder (the first node added, the last removed).
struct VideoPathFactory: Sendable {
    let format: VideoFormat
    let packets: PacketQueue
    let queue: FrameQueue
    let shared: PlaybackAtomics
    let sync: SyncController
    let configuration: EngineConfiguration
    let onEvent: @Sendable (PipelineEvent) -> Void

    /// `offPool` where `makeSegment` and making a decoder may block. Makes the path of `plan`, `setup` compiled,
    /// the decoder chosen by `decoders` from `factories`; while no decoder outputs what the first segment takes,
    /// compiles `setup` again without that segment's entries, down to a path without a Frame Graph.
    /// - Throws: `allCandidatesFailed` if no decoder plays the track then.
    @concurrent
    func make(
        _ setup: FrameGraphSetup,
        plan: FramePlan,
        factories: [any VideoDecoderFactory],
        decoders: ComponentSelector
    ) async throws(EngineError) -> VideoPath {
        var excluded: [Int: String] = [:]
        var plan = plan
        while true {
            let budget = setup.budget(for: plan)
            guard let first = plan.segments.first else {
                let made = try await offPool { () throws(EngineError) in
                    try makeWorker(factories, decoders: decoders, accepted: setup.display, heldFrames: budget.decoderHeldFrames, writer: landing())
                }
                return VideoPath(
                    worker: made.worker, decoders: made.decoders, accepted: setup.display, heldFrames: budget.decoderHeldFrames,
                    frameGraph: nil, undecodable: excluded
                )
            }
            do {
                return try await makeFrameGraph(plan, budget: budget, setup: setup, excluded: excluded, factories: factories, decoders: decoders)
            } catch {
                for entry in first.entries {
                    excluded[entry] = "no video decoder for it: \(error)"
                }
            }
            plan = await offPool { [excluded] in setup.compile(excluded: excluded) }
        }
    }

    /// The landing in front of the queue: written by the decoder's side without a Frame Graph, by its task with one.
    private func landing() -> SeekLandingFilter<FrameQueueWriter> {
        SeekLandingFilter(writer: FrameQueueWriter(queue: queue, shared: shared, sync: sync))
    }

    /// The decoder writing into a new root queue, and the Frame Graph on it built from `plan`, which has segments.
    /// - Throws: Why no decoder outputs what the first segment takes.
    // swiftlint:disable:next function_parameter_count - What `make` chose for this attempt.
    private func makeFrameGraph(
        _ plan: FramePlan,
        budget: VideoFrameBudget,
        setup: FrameGraphSetup,
        excluded: [Int: String],
        factories: [any VideoDecoderFactory],
        decoders: ComponentSelector
    ) async throws(EngineError) -> VideoPath {
        guard let first = plan.segments.first, let capacity = budget.rootQueueCapacity else {
            preconditionFailure("A plan with segments budgets a root queue")
        }
        let root = RootFrameQueue(
            // Set once the decoder is made.
            spec: StreamSpec(video: format, pixelFormat: first.requirements.pixelFormats.first ?? .nv12),
            capacity: capacity,
            lowWater: configuration.videoFrameLowWater,
            producerWakeup: packets.consumerWakeup,
            shared: shared
        )
        let accepted = plan.decoderFormats(display: setup.display)
        let made = try await offPool { () throws(EngineError) in
            try makeWorker(factories, decoders: decoders, accepted: accepted, heldFrames: budget.decoderHeldFrames, writer: root)
        }
        root.setSpec(StreamSpec(video: format, pixelFormat: made.worker.decoder.outputFormat))
        let built = await FrameChain.build(
            setup, root: root, excluded: excluded, timeout: .seconds(configuration.frameGraphFirstFrameTimeout)
        )
        let onEvent = onEvent
        let frameGraph = FrameGraphStage(
            chain: built.chain,
            setup: setup,
            excluded: built.excluded,
            landing: landing(),
            shared: shared,
            configuration: configuration,
            onRebuilt: { onEvent(.frameGraphRebuilt($0)) }
        )
        return VideoPath(
            worker: made.worker, decoders: made.decoders, accepted: accepted, heldFrames: budget.decoderHeldFrames,
            frameGraph: frameGraph, undecodable: excluded
        )
    }

    /// The first of `factories` not failed in `decoders` that outputs a layout in `accepted`, writing into `writer`, its
    /// worker, and the selector that chose it.
    private func makeWorker<Writer: VideoFrameWriter>(
        _ factories: [any VideoDecoderFactory],
        decoders: ComponentSelector,
        accepted: Set<VideoPixelFormat>,
        heldFrames: Int,
        writer: Writer
    ) throws(EngineError) -> (worker: VideoDecodeWorker<Writer>, decoders: ComponentSelector) {
        let sink = VideoFrameSink(writer: writer, shared: shared)
        var decoders = decoders
        let candidates = ComponentSelector.videoDecoders(factories, for: format, accepting: accepted)
        let decoder = try decoders.select(candidates, id: \.id) {
            try VideoTrackPlayback.makeDecoder($0, format: format, accepted: accepted, heldFrames: heldFrames, sink: sink)
        }
        let onEvent = onEvent
        let worker = VideoDecodeWorker(
            decoder: decoder,
            packets: packets,
            sink: sink,
            shared: shared,
            highWater: configuration.videoFrameHighWater,
            onFailure: { onEvent(.videoDecode(String(describing: $0))) },
            onReset: { onEvent(.videoReset($0)) }
        )
        return (worker, decoders)
    }
}
