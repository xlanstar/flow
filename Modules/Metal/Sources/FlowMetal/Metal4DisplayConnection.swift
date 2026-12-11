import FlowDiagnostics
import FlowModuleAPI
import Metal
import Synchronization

/// `Metal4DisplayRuntime` paired with one presenter (docs/architecture/rendering.md#displayruntime): owns the
/// `FrameSubmitter` (queue, frame slots, residency, uniform ring, texture caches) that draws into it, and the
/// `PassMemoryPool` its multi-pass pipelines share.
///
/// The core releases it on the control plane after every pipeline made from it, so the GPU wait in
/// `FrameSubmitter.deinit` never runs on the Render thread.
// @unchecked Sendable: immutable after init but `lastPipeline`, under its lock; the submitter is used on the Render
// thread only, the pool on the control plane only.
final class Metal4DisplayConnection: DisplayConnection, @unchecked Sendable {
    let surface: any MetalPresenter
    let submitter: FrameSubmitter
    let passMemory: PassMemoryPool
    let context: Metal4Context
    /// The plan of the pipeline made last, and what times its passes (`passTimes(for:)`).
    private let lastPipeline = Mutex<(plan: DisplayPlan, timer: DisplayPassTimer?)?>(nil)

    init(surface: any MetalPresenter, context: Metal4Context) throws(MetalError) {
        let destinations = try surface.prepare(device: context.device)
        submitter = try FrameSubmitter(context: context, label: "Flow display", completion: surface.frameCompletion)
        submitter.queue.addResidencySet(destinations)
        passMemory = PassMemoryPool(device: context.device, framesInFlight: FrameSubmitter.maxFramesInFlight)
        self.surface = surface
        self.context = context
    }

    /// `nodes` must be `Metal4ShaderNode`s; each is prepared on this device. `states` empty for none.
    func makePipeline(_ plan: DisplayPlan, nodes: [any ShaderNode], states: [(any NodeState)?] = []) throws -> any DisplayPipeline {
        let pipeline = try Metal4DisplayPipeline(plan: plan, nodes: nodes, states: states, connection: self)
        lastPipeline.withLock { $0 = (plan, pipeline.passTimer) }
        return pipeline
    }

    /// Only a plan with nodes times its passes.
    func passTimes(for plan: DisplayPlan) -> [DisplayPassTime] {
        let timer = lastPipeline.withLock { last in last?.plan == plan ? last?.timer : nil }
        return timer?.times ?? []
    }

    func releaseIdleResources() {
        submitter.releaseIdle()
        passMemory.release()
    }

    /// A read asks for GPU time of every frame for a while (`GPUTimingSampler.readWindowNanoseconds`).
    var statistics: DisplayCounters {
        submitter.sampler.recordRead()
        return submitter.statistics.snapshot()
    }
}
