import FlowComponents
import FlowController
import FlowDiagnostics
import FlowGraph
import FlowPlayerAPI
import os

// docs/architecture/rendering.md#frame-graph: the loaded media's Frame Graph follows `render.frame-nodes`, the node
// types, and the Frame runtimes.
extension PlayerSession {
    /// `render.frame-nodes`, `render.node-types`, or the registered components changed: queues building the Frame Graph
    /// again in the loaded pipeline's `PipelineCommandQueue`, one for the changes made until it runs, which compiles them
    /// then. A load in progress checks when it ends.
    func frameNodesChanged() {
        guard let pipeline, pipeline.video != nil, let ticket = loads.loadedTicket, loads.isCurrent(ticket),
              pendingFrameGraph !== pipeline else { return }
        pendingFrameGraph = pipeline
        pipeline.commands.enqueue { [weak self] in await self?.applyFrameNodes(pipeline, from: ticket) }
    }

    /// Compiles `render.frame-nodes` with the registered node types and runtimes; if the plan differs, builds the Frame
    /// Graph again and decodes again from the position (`VideoTrackPlayback.setFrameGraph`).
    private func applyFrameNodes(_ pipeline: MediaPipeline, from ticket: LoadCoordinator.Ticket) async {
        if pendingFrameGraph === pipeline { pendingFrameGraph = nil }
        guard isLoaded(pipeline, ticket), let video = pipeline.video else { return }
        var setup = video.frameGraphSetup
        setup.entries = player.value(of: .renderFrameNodes)
        setup.types = store.nodeTypes
        setup.runtimes = store.frameRuntimes
        let plan = await setup.compiled()
        guard isLoaded(pipeline, ticket), plan != video.frameGraphPlan else { return }
        FlowLog.engine.publish(.default, "frame graph changed; building it again")
        do {
            guard try await video.setFrameGraph(setup, plan: plan, factories: store.videoDecoderFactories), isLoaded(pipeline, ticket) else {
                return
            }
            restartDecoding(pipeline)
        } catch {
            guard isLoaded(pipeline, ticket) else { return }
            let media = detachMedia()
            fail(error)
            await Self.release(media)
        }
    }
}
