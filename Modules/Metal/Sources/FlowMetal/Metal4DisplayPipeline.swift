import FlowMedia
import FlowModuleAPI
import Metal

/// A compiled Display Graph drawn into a presenter: its passes from the source planes into the destination, blending
/// the overlay when the plan has an `overlay` step and one is drawn.
///
/// What a committed frame reads is owned by the connection's `FrameSubmitter`, or by the encoder's `DisplayResources`,
/// which the frame's slot holds until the GPU finishes. The core releases pipelines before their connection
/// (docs/architecture/engine.md#core-protocols), so releasing one on the Render thread never waits for the GPU.
// @unchecked Sendable: built on the control plane, then used only on the Render thread.
final class Metal4DisplayPipeline: DisplayPipeline, @unchecked Sendable {
    // Unchecked: only `render` mutates it, on the Render thread, so a dynamic check per frame would buy nothing.
    @exclusivity(unchecked) private(set) var encoder: DisplayEncoder
    private let surface: any MetalPresenter
    private let submitter: FrameSubmitter
    private let statistics: MetalDisplayStatistics
    /// The plan's output, which a drawable must match (`Presenter.apply` resizes drawables only with a new plan).
    private let outputWidth: Int
    private let outputHeight: Int
    private let outputFormat: MTLPixelFormat

    /// Times each pass of a plan with nodes; `nil` without nodes, so their frames cost nothing more.
    let passTimer: DisplayPassTimer?
    /// The handler of a frame `passTimer` times: the frame's GPU time, then each pass's.
    private let timedFeedback: MTL4CommitFeedbackHandler?

    /// Passes encoded for the latest frame (docs/benchmark.md#pass-count).
    private(set) var lastEncodedPassCount = 0

    init(
        plan: DisplayPlan,
        nodes: [any ShaderNode] = [],
        states: [(any NodeState)?] = [],
        connection: Metal4DisplayConnection
    ) throws(MetalError) {
        encoder = try DisplayEncoder(plan, context: connection.context, nodes: nodes, states: states, pool: connection.passMemory)
        surface = connection.surface
        submitter = connection.submitter
        statistics = connection.submitter.statistics
        outputWidth = plan.output.size.width
        outputHeight = plan.output.size.height
        outputFormat = MTLPixelFormat(plan.output.pixelFormat)
        let runsNodes = plan.passes.contains { pass in
            switch pass {
            case .node: true
            case .fused(let pass): if case .sampler = pass.fetch { true } else { false }
            }
        }
        passTimer = runsNodes ? DisplayPassTimer(passCount: encoder.passCount, device: connection.context.device) : nil
        if let passTimer {
            let record = submitter.recordFeedback
            // Holds the timer, not the pipeline: Metal keeps the handler until the frame completes.
            timedFeedback = { feedback in
                record(feedback)
                passTimer.complete(feedback)
            }
        } else {
            timedFeedback = nil
        }
    }

    var program: DisplayProgram { encoder.program }

    @discardableResult
    func render(_ frame: VideoFrame, overlay: OverlayFrame?, for vsync: VSyncTiming) -> RenderResult {
        guard let destination = surface.currentDestination() else {
            statistics.recordSkip()
            return .deferred
        }
        // A drawable of the next plan, before its pipeline reaches this thread: drawing would misplace the picture.
        let texture = destination.texture
        guard texture.width == outputWidth, texture.height == outputHeight, texture.pixelFormat == outputFormat,
              let slot = submitter.acquireSlot() else {
            statistics.recordSkip()
            return .deferred
        }
        guard let source = submitter.textures(for: frame.pixelBuffer, slot: slot), source.format == encoder.program.pixelFormat else {
            submitter.abandon(slot)
            statistics.recordSkip()
            return .rejected
        }
        var drawn: DisplayEncoder.Overlay?
        if let overlay, encoder.blendsOverlays, let texture = submitter.overlayTexture(for: overlay.image, slot: slot) {
            drawn = DisplayEncoder.Overlay(texture: texture, frame: overlay)
        } else {
            submitter.releaseIdleOverlays(slot: slot)
        }

        let commandBuffer = submitter.begin(slot)
        let timer = passTimer.flatMap { $0.shouldTime(frame: submitter.nextFrame, sampler: submitter.sampler) ? $0 : nil }
        let encoded = encoder.encode(
            source,
            frame: DisplayEncoder.FrameKey(frame),
            overlay: drawn,
            into: destination.texture,
            headroom: vsync.headroom,
            commandBuffer: commandBuffer,
            bindings: slot.bindings,
            timestamps: timer?.heap
        )
        commandBuffer.endCommandBuffer()
        guard let encoded else {
            submitter.abandon(slot)
            statistics.recordSkip()
            return .deferred
        }

        surface.willCommit(destination, frame: frame, at: vsync.presentationTime)
        slot.resources = encoder.resources
        slot.states = encoder.states
        lastEncodedPassCount = encoded.passes
        var feedback: MTL4CommitFeedbackHandler?
        if encoded.timed, let timer {
            // Longer than its refresh interval or its own duration, the frame takes longer than it shows.
            timer.begin(limit: UInt64(max(vsync.interval, frame.duration.nanoseconds, 0)))
            feedback = timedFeedback
        }
        submitter.commit(slot, drawable: destination.drawable, passes: encoded.passes, redraw: encoded.redraw, feedback: feedback)
        return .committed
    }
}
