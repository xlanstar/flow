import FlowGraph
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import Foundation

/// The video track of one media: its `VideoDecodeWorker` and Video decode thread, the decoders tried for it, and the
/// switch to the next one (docs/architecture/engine.md#decoding); with a Frame Graph its stage, built again when
/// `render.frame-nodes` changes (docs/architecture/rendering.md#frame-graph). Owned by `MediaPipeline` on the control
/// plane.
final class VideoTrackPlayback: PipelineStage {
    /// What `MediaPipelineBuilder` makes off the main actor. A class: a struct of these would add value witnesses to the
    /// binary.
    final class Parts: Sendable {
        let path: VideoPath
        let paths: VideoPathFactory
        let track: Track
        /// What `path` was made from, and it compiled without exclusions.
        let setup: FrameGraphSetup
        let plan: FramePlan

        init(path: VideoPath, paths: VideoPathFactory, track: Track, setup: FrameGraphSetup, plan: FramePlan) {
            self.path = path
            self.paths = paths
            self.track = track
            self.setup = setup
            self.plan = plan
        }
    }

    let track: Track
    let format: VideoFormat
    /// The current decoder's output; a fallback decoder may differ.
    private(set) var outputFormat: VideoPixelFormat
    /// What the decoder's downstream accepts: the first segment's layouts, or without a Frame Graph the display's; every
    /// decoder's `outputFormat` is one of them.
    private var accepted: Set<VideoPixelFormat>
    /// The `heldFrames` of decoders made from now on.
    private var heldFrames: Int
    /// The current decoder's `heldFrames`.
    private var decoderHeldFrames: Int
    /// The current decoder's `usesHeldFrames`: without it, holding more frames needs no other decoder.
    private var decoderUsesHeldFrames: Bool
    /// The current decoder's `outputIsNative`; a fallback decoder may differ.
    private var outputIsNative: Bool
    /// Frames for the Render thread.
    var queue: FrameQueue { paths.queue }
    /// Between the decoder and `queue`; `nil` without one. Runs as part of this stage.
    private(set) var frameGraph: FrameGraphStage?
    /// What the Frame Graph is built from: `render.frame-nodes`, the node types and runtimes, and the display's part.
    private(set) var frameGraphSetup: FrameGraphSetup
    /// `frameGraphSetup` compiled without exclusions; another plan builds the Frame Graph again (`setFrameGraph`).
    private(set) var frameGraphPlan: FramePlan
    /// Without a Frame Graph, `frameGraphPlan`'s entries no decoder outputs a layout for, with why.
    private var undecodable: [Int: String]
    private var worker: any VideoDecodeWorkerControl
    private var decoders: ComponentSelector
    private let paths: VideoPathFactory
    private let shared: PlaybackAtomics
    private var thread: DataThread?

    init(_ parts: Parts, shared: PlaybackAtomics) {
        let path = parts.path
        track = parts.track
        format = parts.paths.format
        outputFormat = path.worker.decoder.outputFormat
        outputIsNative = path.worker.decoder.outputIsNative
        accepted = path.accepted
        heldFrames = path.heldFrames
        decoderHeldFrames = path.heldFrames
        decoderUsesHeldFrames = path.worker.decoder.usesHeldFrames
        worker = path.worker
        frameGraph = path.frameGraph
        decoders = path.decoders
        paths = parts.paths
        frameGraphSetup = parts.setup
        frameGraphPlan = parts.plan
        undecodable = path.undecodable
        self.shared = shared
        parts.paths.queue.setDecoderWrites(path.frameGraph == nil)
    }

    /// The frames for the display, which the Display Graph is compiled for (`DisplayBinding.setSource`) and whose
    /// `frameRate` it syncs to: the Frame Graph's output, or without one the current decoder's.
    var source: StreamSpec { frameGraph?.output ?? decoderOutput }

    /// The current decoder's frames.
    private var decoderOutput: StreamSpec { StreamSpec(video: format, pixelFormat: outputFormat) }

    /// `ActiveComponents.videoDecoder`.
    var decoderID: String? { decoders.chosen }

    /// The track's packets, which the Demux thread fills.
    var packets: PacketQueue { worker.packets }

    /// `PlayerStatistics.video` with the display's `output`.
    func statistics(output: PlayerStatistics.Output?) -> PlayerStatistics.Video {
        PlayerStatistics.Video(source: format, pixelFormat: outputFormat.name, isNativeLayout: outputIsNative, output: output)
    }

    /// Sets `statistics.frameSegments`, `prereadFrames`, and `nodes`.
    func frameGraphStatistics(into statistics: inout PlayerStatistics) {
        guard let frameGraph else {
            // Nodes kept in the plan without a Frame Graph: no decoder took their segment's layouts.
            statistics.nodes = frameGraphPlan.nodeStatuses(entries: frameGraphSetup.entries) { _ in nil }.map { status in
                var status = status
                if status.skippedReason == nil, case .frame(let entry) = status.position { status.skippedReason = undecodable[entry] }
                return status
            }
            return
        }
        (statistics.frameSegments, statistics.nodes) = frameGraph.statistics()
        statistics.prereadFrames = queue.count
    }

    /// Wakes the Video decode thread, and the Frame Graph, to notice a seek.
    func wake() {
        worker.wakeup.signal()
        frameGraph?.wake()
    }

    // MARK: PipelineStage

    var threadID: UInt64? { thread?.threadID }

    func start() {
        startDecoding()
        frameGraph?.start()
    }

    func requestStop() {
        wake()
        frameGraph?.requestStop()
    }

    nonisolated(nonsending) func join() async {
        await thread?.join()
        await frameGraph?.join()
    }

    private func startDecoding() {
        assert(thread == nil, "The previous Video decode thread was not joined")
        thread = DataThread(name: "Flow.VideoDecode", qualityOfService: .userInitiated) { [worker] in worker.run() }
        thread?.start()
    }

    /// Stops the Video decode thread and waits for it.
    private nonisolated(nonsending) func haltDecoding() async {
        worker.halt()
        await thread?.join()
        thread = nil
    }

    // MARK: Decoder fallback

    /// docs/architecture/engine.md#decoding: restarts the Video decode thread with the next video decoder, made off the
    /// main actor from the currently registered `factories`; its `outputFormat` may differ, so the display recompiles
    /// for it (`DisplayBinding.setSource`). Returns `false` if the pipeline stopped meanwhile. Run in
    /// `PipelineCommandQueue`.
    /// - Parameter reason: Why the current decoder failed; `nil` if it did not, and the first of `factories` that has
    ///   not failed is preferred (docs/architecture/modules.md#enabling-and-disabling).
    /// - Throws: `allCandidatesFailed`, listing the decoders that failed before, `reason` for this one included.
    nonisolated(nonsending) func replaceDecoder(_ factories: [any VideoDecoderFactory], reason: String?) async throws(EngineError) -> Bool {
        await haltDecoding()
        guard !shared.isStopping else { return false }
        var selector = decoders
        if let reason { selector.fail(reason) }
        let heldFrames = heldFrames
        let choice = try await Self.makeDecoder(
            factories, selector: selector, format: format, accepted: accepted, heldFrames: heldFrames, sink: worker.frameSink
        )
        // Stopped meanwhile: the new decoder is released here.
        guard !shared.isStopping else { return false }
        // The decode thread has exited, so the old decoder is released here on the control plane.
        outputFormat = choice.decoder.outputFormat
        outputIsNative = choice.decoder.outputIsNative
        frameGraph?.setInput(decoderOutput)
        decoderHeldFrames = heldFrames
        decoderUsesHeldFrames = choice.decoder.usesHeldFrames
        worker.decoder = choice.decoder
        decoders = choice.selector
        worker.resume()
        startDecoding()
        return true
    }

    /// Whether the current decoder holds `frames` (docs/architecture/engine.md#frame-budget): it was made for at least as
    /// many, or bounds no pool by them.
    private func decoderHolds(_ frames: Int) -> Bool {
        !decoderUsesHeldFrames || decoderHeldFrames >= frames
    }

    // MARK: Frame Graph (docs/architecture/rendering.md#frame-graph)

    /// `render.frame-nodes`, the node types, or the Frame runtimes changed, so that `setup` compiles to `plan`, another
    /// than `frameGraphPlan`, or the display changed (`setDisplay`). If the decoder fits the new first segment, builds
    /// only the chain again while the current one runs; otherwise, as when the first node is added or the last removed,
    /// makes a new path, its decoder included, while the current one runs, and replaces it. Returns whether to decode
    /// again from the position, like `replaceDecoder`. Run in `PipelineCommandQueue`.
    /// - Throws: `allCandidatesFailed` if no decoder plays the track.
    nonisolated(nonsending) func setFrameGraph(
        _ setup: FrameGraphSetup,
        plan: FramePlan,
        factories: [any VideoDecoderFactory]
    ) async throws(EngineError) -> Bool {
        let budget = setup.budget(for: plan)
        guard let first = plan.segments.first else {
            guard frameGraph != nil else {
                (frameGraphSetup, frameGraphPlan, undecodable) = (setup, plan, [:])
                return false
            }
            return try await replacePath(setup, plan: plan, factories: factories)
        }
        guard let frameGraph, first.requirements.pixelFormats.contains(outputFormat), decoderHolds(budget.decoderHeldFrames) else {
            return try await replacePath(setup, plan: plan, factories: factories)
        }
        let root = frameGraph.root
        let built = await FrameChain.build(
            setup, root: root, excluded: [:], timeout: .seconds(paths.configuration.frameGraphFirstFrameTimeout)
        )
        guard !shared.isStopping else { return false }
        switch built {
        case .chain(let chain, let excluded):
            (frameGraphSetup, frameGraphPlan) = (setup, plan)
            frameGraph.replace(chain: chain, setup: setup, excluded: excluded)
            accepted = plan.decoderFormats(display: setup.display)
            heldFrames = budget.decoderHeldFrames
            return true
        case .needsDecoder(let excluded):
            // Building left the first segment out, and the next one does not take the decoder's output.
            return try await replacePath(setup, plan: plan, excluded: excluded, factories: factories)
        }
    }

    /// docs/architecture/rendering.md#frame-graph: the first segment of `stage`'s chain, built again after a bypass or
    /// a decoder fallback, does not take the decoder's output. Makes a path whose decoder outputs what it takes, as at
    /// load, leaving out what `stage` did and going on with its statistics. Returns whether to decode again from the
    /// position, like `replaceDecoder`; `false` if `stage` was replaced meanwhile.
    /// - Throws: `allCandidatesFailed` if no decoder plays the track.
    nonisolated(nonsending) func replaceDecoder(
        for stage: ObjectIdentifier,
        factories: [any VideoDecoderFactory]
    ) async throws(EngineError) -> Bool {
        guard let frameGraph, ObjectIdentifier(frameGraph) == stage else { return false }
        let excluded = frameGraph.setup.excluded
        return try await replacePath(frameGraphSetup, plan: frameGraphPlan, excluded: excluded, factories: factories, carrying: frameGraph)
    }

    /// Makes the path of `plan` without the entries in `excluded` while the current one runs, then stops the current one
    /// and starts the new one. Keeps the current one if neither has a Frame Graph (no decoder takes the new nodes'
    /// layouts). The new Frame Graph goes on from the statistics of `previous`, of the same `render.frame-nodes`.
    private nonisolated(nonsending) func replacePath(
        _ setup: FrameGraphSetup,
        plan: FramePlan,
        excluded: [Int: String] = [:],
        factories: [any VideoDecoderFactory],
        carrying previous: FrameGraphStage? = nil
    ) async throws(EngineError) -> Bool {
        let built = excluded.isEmpty ? plan : await offPool { setup.compile(excluded: excluded) }
        let path = try await paths.make(setup, plan: built, excluded: excluded, factories: factories, decoders: decoders)
        // Stopped meanwhile: the new path is released here.
        guard !shared.isStopping else { return false }
        // The decoder writing into the queue already, like the new one: the new path is released here.
        guard path.frameGraph != nil || frameGraph != nil else {
            (frameGraphSetup, frameGraphPlan, undecodable) = (setup, plan, path.undecodable)
            return false
        }
        await haltDecoding()
        if let frameGraph {
            frameGraph.requestStop()
            await frameGraph.join()
        }
        guard !shared.isStopping else { return false }
        // An asynchronous decoder may still push; after `flush` it does not, so the new path is the queue's only writer.
        worker.decoder.flush()
        (frameGraphSetup, frameGraphPlan, undecodable) = (setup, plan, path.undecodable)
        worker = path.worker
        decoders = path.decoders
        outputFormat = path.worker.decoder.outputFormat
        outputIsNative = path.worker.decoder.outputIsNative
        accepted = path.accepted
        heldFrames = path.heldFrames
        decoderHeldFrames = path.heldFrames
        decoderUsesHeldFrames = path.worker.decoder.usesHeldFrames
        if let previous, let stage = path.frameGraph { stage.carryStatistics(from: previous) }
        frameGraph = path.frameGraph
        queue.setDecoderWrites(path.frameGraph == nil)
        start()
        return true
    }

    // MARK: Reselection (docs/architecture/modules.md#enabling-and-disabling)

    /// The display runtime changed to one taking `display` with `framesInFlight` on the GPU: decoders are made from now
    /// on for it, and Frame Graphs built for it; `reselectDecoder` builds the current one again.
    func setDisplay(_ display: Set<VideoPixelFormat>, framesInFlight: Int) {
        frameGraphSetup.display = display
        frameGraphSetup.displayFramesInFlight = framesInFlight
        guard frameGraph == nil else { return }
        accepted = display
        heldFrames = frameGraphSetup.budget(for: FramePlan()).decoderHeldFrames
    }

    /// Builds the Frame Graph again if it was built for another display (`setDisplay`), then replaces the decoder if a
    /// load now would choose another of `factories`, skipping those that failed for the track, or if it does not fit the
    /// display. Returns whether either did, like `replaceDecoder`. Run in `PipelineCommandQueue`.
    nonisolated(nonsending) func reselectDecoder(_ factories: [any VideoDecoderFactory]) async throws(EngineError) -> Bool {
        var rebuilt = false
        if let built = frameGraph?.setup.setup,
           built.display != frameGraphSetup.display || built.displayFramesInFlight != frameGraphSetup.displayFramesInFlight {
            rebuilt = try await setFrameGraph(frameGraphSetup, plan: frameGraphPlan, factories: factories)
            guard !shared.isStopping else { return false }
        }
        let fits = accepted.contains(outputFormat) && decoderHolds(heldFrames)
        let preferred = await Self.preferredDecoder(factories, selector: decoders, format: format, accepted: accepted)
        guard !fits || preferred != decoders.chosen else { return rebuilt }
        return try await replaceDecoder(factories, reason: nil) || rebuilt
    }

    /// `offPool`, like `make`: `support` may query the system.
    private static func preferredDecoder(
        _ factories: [any VideoDecoderFactory],
        selector: ComponentSelector,
        format: VideoFormat,
        accepted: Set<VideoPixelFormat>
    ) async -> String? {
        await offPool { selector.preferred(ComponentSelector.videoDecoders(factories, for: format, accepting: accepted).factories.map(\.id)) }
    }

    /// The first of `factories` that has not failed in `selector` and outputs a layout the display accepts; `offPool`.
    // swiftlint:disable:next function_parameter_count - Off the main actor, so it takes what `make` needs, not `self`.
    private static func makeDecoder(
        _ factories: [any VideoDecoderFactory],
        selector: ComponentSelector,
        format: VideoFormat,
        accepted: Set<VideoPixelFormat>,
        heldFrames: Int,
        sink: any FrameSink
    ) async throws(EngineError) -> sending DecoderChoice<any VideoDecoder> {
        try await offPool { () throws(EngineError) in
            var selector = selector
            let candidates = ComponentSelector.videoDecoders(factories, for: format, accepting: accepted)
            let decoder = try selector.select(candidates, id: \.id) {
                try makeDecoder($0, format: format, accepted: accepted, heldFrames: heldFrames, sink: sink)
            }
            return DecoderChoice(decoder: decoder, selector: selector)
        }
    }

    /// `factory`'s decoder for a layout in `accepted`, delaying no more than the queue takes; at load and on fallback.
    static func makeDecoder(
        _ factory: any VideoDecoderFactory,
        format: VideoFormat,
        accepted: Set<VideoPixelFormat>,
        heldFrames: Int,
        sink: any FrameSink
    ) throws -> any VideoDecoder {
        let decoder = try factory.make(format, accepting: accepted, heldFrames: heldFrames, sink: sink)
        guard accepted.contains(decoder.outputFormat) else { throw OutputFormatNotAccepted(format: decoder.outputFormat) }
        guard decoder.outputDelay <= VideoDecoderLimits.maxOutputDelay else { throw OutputDelayTooLong(delay: decoder.outputDelay) }
        return decoder
    }
}

/// A video decoder's `outputFormat` outside the `accepting` it was made with; checked so that it fails as a decoder
/// rather than in the display.
struct OutputFormatNotAccepted: Error, CustomStringConvertible {
    var format: VideoPixelFormat
    var description: String { "output format \(format) is outside the accepted layouts" }
}

/// A decoder made for a fallback, and the selector that chose it.
struct DecoderChoice<Decoder> {
    var decoder: Decoder
    var selector: ComponentSelector
}
