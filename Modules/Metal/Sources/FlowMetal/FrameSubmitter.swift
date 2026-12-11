import CoreVideo
import FlowDiagnostics
import FlowModuleAPI
import Metal

/// Reusable per-frame resources; one per in-flight frame.
final class FrameSlot {
    /// Into `FrameSubmitter`'s slots.
    let index: Int
    let allocator: any MTL4CommandAllocator
    // Unchecked: Render thread only, like `FrameSubmitter`'s state; a dynamic check would cost every frame.
    @exclusivity(unchecked) private(set) var commandBuffer: any MTL4CommandBuffer
    /// Built once per command buffer so commits create no array.
    @exclusivity(unchecked) private(set) var commandBuffers: [any MTL4CommandBuffer]
    /// Pass memory resident on the queue for an earlier frame of `commandBuffer` has left it since; `FrameSubmitter.begin`
    /// gives the slot a new command buffer.
    @exclusivity(unchecked) var needsNewCommandBuffer = false
    let options: MTL4CommitOptions
    /// The submitter's argument table and this slot's region of its uniform ring.
    let bindings: DisplayEncoder.Bindings
    /// Event value signaled when the GPU finishes this slot's latest frame.
    var frame: UInt64 = 0
    // Metal 4 does not retain resources; keep what the GPU reads until `frame` completes, and hold the decoder's
    // buffer so it is not recycled and overwritten mid-read.
    var pixelBuffer: CVPixelBuffer?
    var source: SourceTextures?
    /// The overlay drawn, held like the decoded buffer: its renderer must not reuse it mid-read.
    var overlay: CVPixelBuffer?
    var overlayTexture: OverlayTexture?
    /// The multi-pass plan's textures and uniforms this slot's frame uses.
    var resources: DisplayResources?
    /// `DisplayEncoder.states` of the pipeline this slot's frame uses.
    @exclusivity(unchecked) var states: [(any NodeState)?] = []

    init(index: Int, device: any MTLDevice, bindings: DisplayEncoder.Bindings) throws(MetalError) {
        guard let allocator = device.makeCommandAllocator(), let commandBuffer = device.makeCommandBuffer() else {
            throw .commandQueueCreation
        }
        self.index = index
        self.allocator = allocator
        self.commandBuffer = commandBuffer
        commandBuffers = [commandBuffer]
        self.bindings = bindings
        options = MTL4CommitOptions()
    }

    /// Once the slot's frame completed. Keeps the old command buffer if Metal makes none.
    func renewCommandBuffer(device: any MTLDevice) {
        guard let commandBuffer = device.makeCommandBuffer() else { return }
        self.commandBuffer = commandBuffer
        commandBuffers = [commandBuffer]
        needsNewCommandBuffer = false
    }
}

/// Submission state for one presenter, owned by its `Metal4DisplayConnection` (docs/architecture/rendering.md#displayruntime):
/// a Metal 4 queue, at most three frames in flight throttled by a `MTLSharedEvent`, reused allocators, one argument
/// table, and a uniform ring; what the frames sample is in its `SurfaceResidency`, and the multi-pass `PassMemory` the
/// frames use is resident on the queue.
///
/// Render thread only after creation. Never blocks there: when all slots are busy the frame is skipped.
/// `deinit` waits for the GPU, so resources and held pixel buffers outlive every committed frame; the connection is
/// released on the control plane, never on the Render thread.
// @unchecked Sendable: created on the control plane and handed to the Render thread; mutable state is touched only there
// (and by `waitUntilIdle` and `releaseIdle` when the Render thread no longer renders).
final class FrameSubmitter: @unchecked Sendable {
    /// Metal feedback thread, once per commit in commit order: GPU end (`CACurrentMediaTime` seconds), GPU time in
    /// nanoseconds, and whether the frame failed.
    typealias Completion = @Sendable (_ gpuEndTime: CFTimeInterval, _ gpuNanoseconds: UInt64, _ failed: Bool) -> Void

    static let maxFramesInFlight = 3

    let context: Metal4Context
    /// Counters of this presenter's frames (`DisplayConnection.statistics`).
    let statistics: MetalDisplayStatistics
    let queue: any MTL4CommandQueue
    /// The source and overlay textures of this presenter's frames.
    let residency: SurfaceResidency
    /// Which commits report GPU time; every one when there is a `Completion`.
    let sampler: GPUTimingSampler
    /// Added to a slot's options before every measured commit (`GPUTimingSampler`); records the frame's GPU time.
    let recordFeedback: MTL4CommitFeedbackHandler
    private let event: any MTLSharedEvent
    private let slots: [FrameSlot]
    // Unchecked below: only one thread touches them at a time (see above), and a dynamic check would cost every frame.
    @exclusivity(unchecked) private var nextSlot = 0
    /// Event value of the latest commit.
    @exclusivity(unchecked) private(set) var submittedFrame: UInt64 = 0
    /// Whose set is on the queue for the latest committed frame.
    @exclusivity(unchecked) private(set) var residentMemory: PassMemory?
    /// Memory replaced on the queue, and the last frame that used it; its set leaves once that frame completes. At most
    /// one per frame in flight.
    @exclusivity(unchecked) private(set) var retiredMemory: [(memory: PassMemory, lastFrame: UInt64)] = []

    init(context: Metal4Context, label: String, completion: Completion? = nil) throws(MetalError) {
        let device = context.device
        let queueDescriptor = MTL4CommandQueueDescriptor()
        queueDescriptor.label = label
        guard let queue = try? device.makeMTL4CommandQueue(descriptor: queueDescriptor), let event = device.makeSharedEvent(),
              let uniforms = device.makeBuffer(length: DisplayEncoder.uniformStride * Self.maxFramesInFlight, options: .storageModeShared)
        else { throw .commandQueueCreation }
        let argumentTable = try DisplayEncoder.makeArgumentTable(device: device)
        let statistics = MetalDisplayStatistics()
        let residency = try SurfaceResidency(device: device, label: label, slots: Self.maxFramesInFlight, statistics: statistics)
        let sampler = GPUTimingSampler(measuresEveryFrame: completion != nil)
        var slots: [FrameSlot] = []
        for index in 0..<Self.maxFramesInFlight {
            try slots.append(FrameSlot(
                index: index,
                device: device,
                bindings: DisplayEncoder.Bindings(table: argumentTable, uniforms: uniforms, offset: index * DisplayEncoder.uniformStride)
            ))
        }
        recordFeedback = { feedback in
            let nanoseconds = max(feedback.gpuEndTime - feedback.gpuStartTime, 0) * 1e9
            let failed = feedback.error != nil
            statistics.recordCompletion(gpuNanoseconds: UInt64(nanoseconds), failed: failed)
            sampler.recordCompletion(failed: failed)
            completion?(feedback.gpuEndTime, UInt64(nanoseconds), failed)
        }

        uniforms.label = "\(label) uniforms"
        residency.set.addAllocation(uniforms)
        residency.set.commit()
        queue.addResidencySet(residency.set)

        self.context = context
        self.statistics = statistics
        self.queue = queue
        self.residency = residency
        self.sampler = sampler
        self.event = event
        self.slots = slots
        retiredMemory.reserveCapacity(Self.maxFramesInFlight)
    }

    deinit {
        // The residency's own deinit then empties its set, which no frame reads any more.
        waitUntilIdle()
        for slot in slots { release(slot) }
        releaseRetiredMemory(completed: .max)
    }

    /// Event value the next commit signals.
    var nextFrame: UInt64 { submittedFrame + 1 }

    /// Frames committed but not yet finished by the GPU.
    var framesInFlight: Int { Int(submittedFrame - min(event.signaledValue, submittedFrame)) }

    /// Render thread. A free slot for the next frame, or `nil` when `maxFramesInFlight` frames are in flight.
    func acquireSlot() -> FrameSlot? {
        let completed = event.signaledValue
        for slot in slots where slot.frame <= completed {
            release(slot)
        }
        releaseRetiredMemory(completed: completed)
        let slot = slots[nextSlot]
        return slot.frame <= completed ? slot : nil
    }

    /// Render thread. Source textures for `pixelBuffer`, held by `slot` until its frame completes
    /// (`SurfaceResidency.sourceTextures`).
    func textures(for pixelBuffer: CVPixelBuffer, slot: FrameSlot) -> SourceTextures? {
        let found = residency.sourceTextures(for: pixelBuffer, frame: submittedFrame + 1, completed: event.signaledValue, slot: slot.index)
        guard let found else { return nil }
        slot.pixelBuffer = pixelBuffer
        slot.source = found
        return found
    }

    /// Render thread. The texture of overlay image `pixelBuffer`, held by `slot` until its frame completes; `nil` if it
    /// is not an IOSurface-backed BGRA buffer.
    func overlayTexture(for pixelBuffer: CVPixelBuffer, slot: FrameSlot) -> (any MTLTexture)? {
        let found = residency.overlayTexture(for: pixelBuffer, frame: submittedFrame + 1, completed: event.signaledValue, slot: slot.index)
        guard let found else { return nil }
        slot.overlay = pixelBuffer
        slot.overlayTexture = found
        return found.texture
    }

    /// Render thread, for a frame without an overlay (`SurfaceResidency.releaseIdleOverlays`).
    func releaseIdleOverlays(slot: FrameSlot) {
        residency.releaseIdleOverlays(frame: submittedFrame + 1, completed: event.signaledValue, slot: slot.index)
    }

    /// Render thread. Starts encoding into `slot`'s command buffer, reusing its allocator.
    func begin(_ slot: FrameSlot) -> any MTL4CommandBuffer {
        if slot.needsNewCommandBuffer { slot.renewCommandBuffer(device: context.device) }
        slot.allocator.reset()
        slot.commandBuffer.beginCommandBuffer(allocator: slot.allocator)
        return slot.commandBuffer
    }

    /// Render thread. Commits `slot`'s ended command buffer; presents `drawable` once rendering finishes. `redraw`: the
    /// frame ran only `DisplayPlan.redrawPasses`. `feedback`: the frame's handler in place of the sampled one, which it
    /// must call (`recordFeedback`), e.g. to resolve the time of each pass.
    func commit(
        _ slot: FrameSlot,
        drawable: (any MTLDrawable)?,
        passes: Int,
        redraw: Bool = false,
        feedback: MTL4CommitFeedbackHandler? = nil
    ) {
        residency.commit()
        let memoryChanged = slot.resources?.memory !== residentMemory
        if memoryChanged { makeResident(slot.resources?.memory) }
        submittedFrame += 1
        slot.frame = submittedFrame
        nextSlot = (nextSlot + 1) % slots.count
        if let drawable { queue.waitForDrawable(drawable) }
        if let feedback {
            slot.options.addFeedbackHandler(feedback)
            queue.commit(slot.commandBuffers, options: slot.options)
        } else if sampler.measure(frame: submittedFrame) {
            // Metal drops feedback handlers after the commit that used them, so re-add one per measured frame.
            slot.options.addFeedbackHandler(recordFeedback)
            queue.commit(slot.commandBuffers, options: slot.options)
        } else {
            // Without options: even empty ones cost the commit 2 allocations.
            queue.commit(slot.commandBuffers)
        }
        if let drawable { queue.signalDrawable(drawable) }
        queue.signalEvent(event, value: submittedFrame)
        // After the commit: the memory may be freed now, and this slot's command buffer was not yet marked for renewal.
        if memoryChanged { releaseRetiredMemory(completed: event.signaledValue) }
        FlowMetrics.increment(.commandBufferSubmit)
        statistics.recordSubmit(passes: passes, inFlight: framesInFlight, redraw: redraw)
        drawable?.present()
    }

    /// Render thread. Gives back a slot acquired but not committed (the frame was skipped).
    func abandon(_ slot: FrameSlot) {
        if slot.frame <= event.signaledValue { release(slot) }
    }

    /// Control plane, once no pipeline draws with this submitter (`DisplayConnection.releaseIdleResources`): waits up to
    /// `timeoutMilliseconds` for the frames in flight, then releases every slot's frame, every cached texture, and the
    /// pass memory's residency; what a frame still in flight after the timeout reads stays.
    func releaseIdle(timeoutMilliseconds: UInt64 = 1000) {
        // Once idle, entries used past the last commit belong to skipped frames, which the GPU never reads.
        let completed = waitUntilIdle(timeoutMilliseconds: timeoutMilliseconds) ? UInt64.max : event.signaledValue
        for slot in slots where slot.frame <= completed {
            release(slot)
        }
        if completed == .max { makeResident(nil) }
        releaseRetiredMemory(completed: completed)
        residency.releaseIdle(completed: completed)
    }

    /// Blocks until the GPU finishes every committed frame. Control plane, or tests; never the Render thread.
    @discardableResult
    func waitUntilIdle(timeoutMilliseconds: UInt64 = 1000) -> Bool {
        event.wait(untilSignaledValue: submittedFrame, timeoutMS: timeoutMilliseconds)
    }

    /// `memory`'s set joins the queue before the first frame that uses it; the one it replaces is retired with the
    /// latest committed frame, the last that used it so far. Memory back before its retirement completes (a pipeline
    /// made earlier, drawn again) stays on the queue.
    private func makeResident(_ memory: PassMemory?) {
        if let memory {
            if let index = retiredMemory.firstIndex(where: { $0.memory === memory }) {
                retiredMemory.remove(at: index)
            } else {
                queue.addResidencySet(memory.residencySet)
            }
        }
        if let residentMemory { retiredMemory.append((residentMemory, submittedFrame)) }
        residentMemory = memory
    }

    /// Takes off the queue the retired memory of frames through `completed`; the last reference frees it.
    private func releaseRetiredMemory(completed: UInt64) {
        guard !retiredMemory.isEmpty else { return }
        var removed = false
        for retired in retiredMemory where retired.lastFrame <= completed {
            queue.removeResidencySet(retired.memory.residencySet)
            removed = true
        }
        guard removed else { return }
        retiredMemory.removeAll { $0.lastFrame <= completed }
        // Under shader validation, a command buffer keeps the heap of every residency set on the queue at its commits,
        // unretained, through later reuse (`MTL4GPUDebugCommandBuffer`'s `HeapUsageTable`): committing it again once
        // the heap is freed crashes Metal. So every slot draws its next frame in a new command buffer. Kept without
        // validation too, so tests run the shipped path; memory changes only with the plan.
        for slot in slots { slot.needsNewCommandBuffer = true }
    }

    private func release(_ slot: FrameSlot) {
        slot.pixelBuffer = nil
        slot.source = nil
        slot.overlay = nil
        slot.overlayTexture = nil
        slot.resources = nil
        // Checked first: storing even an empty array retains it, for every finished slot on every acquire.
        if !slot.states.isEmpty { slot.states = [] }
        residency.release(slot: slot.index)
    }
}
