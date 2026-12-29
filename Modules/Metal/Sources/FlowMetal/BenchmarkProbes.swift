// Only with the `Metrics` trait, so the app does not ship them (docs/benchmark.md#infrastructure).
#if Metrics
import CoreVideo
import FlowDiagnostics
public import FlowMedia
public import FlowModuleAPI
import FlowShaderABI
import Foundation
import IOSurface
import Metal
import Synchronization

// Work of internal types for Micro benchmarks and ShaderBench, reached through contract types only, so the types and
// their frameworks stay internal (docs/architecture/packages.md#boundary-rules). Each call stores or returns its result, so
// the optimizer cannot drop the work.

/// `FrameSubmitter`'s texture lookups without residency; frame numbers start at 1 for each probe.
@_spi(Benchmark) public final class TextureCacheProbe {
    private let sources: SurfaceTextureCache<SourceTextures>
    private let overlays: SurfaceTextureCache<OverlayTexture>
    // Unchecked: a dynamic exclusivity check would be measured too.
    @exclusivity(unchecked) private var source: SourceTextures?
    @exclusivity(unchecked) private var overlay: OverlayTexture?

    public init() throws(MetalError) {
        guard let device = MTLCreateSystemDefaultDevice() else { throw .unsupportedDevice }
        sources = SurfaceTextureCache(device: device)
        overlays = SurfaceTextureCache(device: device)
    }

    /// The plane textures of `frame` for frame number `number`, with frames through `completed` finished on the GPU.
    public func sourceTextures(_ frame: VideoFrame, number: UInt64, completed: UInt64) {
        source = sources.textures(for: frame.pixelBuffer, frame: number, completed: completed, created: { _ in }, evicted: { _ in })?.textures
    }

    /// The texture of `overlay`'s image, as `sourceTextures`.
    public func overlayTexture(_ overlay: OverlayFrame, number: UInt64, completed: UInt64) {
        self.overlay = overlays.textures(for: overlay.image, frame: number, completed: completed, created: { _ in }, evicted: { _ in })?.textures
    }
}

/// A `DisplayProgram`'s per-frame uniforms.
@_spi(Benchmark) public struct DisplayProgramProbe {
    /// Opaque `DisplayUniforms`, for the benchmark to consume.
    public struct Uniforms {
        fileprivate let value: DisplayUniforms
    }

    private let program: DisplayProgram

    public init(_ plan: DisplayPlan) throws(MetalError) {
        program = try DisplayProgram(plan)
    }

    /// Uniforms for planes of the given sizes.
    public func uniforms(luma: PixelSize, chroma: PixelSize) -> Uniforms {
        Uniforms(value: program.uniforms(luma: luma, chroma: chroma))
    }
}

/// `DisplayEncoder.encode` of one frame into a command buffer that is ended but never committed, so the GPU stays idle.
@_spi(Benchmark) public final class DisplayEncoderProbe {
    // Unchecked: a dynamic exclusivity check would be measured too.
    @exclusivity(unchecked) private var encoder: DisplayEncoder
    private let allocator: any MTL4CommandAllocator
    private let commandBuffer: any MTL4CommandBuffer
    private let bindings: DisplayEncoder.Bindings
    private let source: SourceTextures
    private let target: any MTLTexture
    private let overlay: DisplayEncoder.Overlay?

    /// `frame` drawn into a target of `plan`'s output, with `overlay` if `plan` blends one.
    public init(_ plan: DisplayPlan, frame: VideoFrame, overlay: OverlayFrame?) throws(MetalError) {
        let context = try Metal4Context()
        let device = context.device
        encoder = try DisplayEncoder(plan, context: context, pool: PassMemoryPool(device: device, framesInFlight: 1))
        guard let allocator = device.makeCommandAllocator(),
              let commandBuffer = device.makeCommandBuffer(),
              let uniforms = device.makeBuffer(length: DisplayEncoder.uniformStride, options: .storageModeShared),
              let surface = CVPixelBufferGetIOSurface(frame.pixelBuffer)?.takeUnretainedValue(),
              let source = SourceTextures.make(surface, of: frame.pixelBuffer, device: device, descriptor: SourceTextures.makeDescriptor())
        else { throw .commandQueueCreation }
        self.allocator = allocator
        self.commandBuffer = commandBuffer
        bindings = try DisplayEncoder.Bindings(table: DisplayEncoder.makeArgumentTable(device: device), uniforms: uniforms, offset: 0)
        self.source = source
        let size = plan.output.size
        target = try SurfaceTexture.makeTexture(
            device: device,
            surface: SurfaceTexture.makeSurface(size: size, pixelFormat: plan.output.pixelFormat, counted: false),
            size: size,
            pixelFormat: plan.output.pixelFormat,
            counted: false
        )
        self.overlay = try overlay.map { overlay throws(MetalError) in
            guard let surface = CVPixelBufferGetIOSurface(overlay.image)?.takeUnretainedValue(),
                  let texture = OverlayTexture.make(surface, of: overlay.image, device: device, descriptor: OverlayTexture.makeDescriptor())
            else { throw .commandQueueCreation }
            return DisplayEncoder.Overlay(texture: texture.texture, frame: overlay)
        }
    }

    /// Encodes the frame as `Metal4DisplayPipeline.render` does between `begin` and `commit`; `false` if Metal made no
    /// encoder.
    public func encode() -> Bool {
        allocator.reset()
        commandBuffer.beginCommandBuffer(allocator: allocator)
        let encoded = encoder.encode(source, overlay: overlay, into: target, commandBuffer: commandBuffer, bindings: bindings)
        commandBuffer.endCommandBuffer()
        return encoded != nil
    }
}

/// `Metal4DisplayPipeline.render` into a presenter that, like `MetalLayerPresenter`, reports no completion, so GPU time is
/// sampled (`GPUTimingSampler`); drawn offscreen into one target.
@_spi(Benchmark) public final class SampledRenderProbe {
    let connection: Metal4DisplayConnection
    private let pipeline: any DisplayPipeline
    private let drainAllocator: any MTL4CommandAllocator
    private let drainBuffers: [any MTL4CommandBuffer]
    private let drainOptions = MTL4CommitOptions()
    private let drained = CompletionCount()

    public init(_ plan: DisplayPlan) throws {
        let context = try Metal4Context()
        let target = UnreportedTarget(size: plan.output.size, pixelFormat: plan.output.pixelFormat)
        connection = try Metal4DisplayConnection(surface: target, context: context)
        pipeline = try connection.makePipeline(plan, nodes: [])
        guard let allocator = context.device.makeCommandAllocator(), let buffer = context.device.makeCommandBuffer() else {
            throw MetalError.commandQueueCreation
        }
        drainAllocator = allocator
        drainBuffers = [buffer]
    }

    @discardableResult
    public func render(_ frame: VideoFrame, overlay: OverlayFrame?, for vsync: VSyncTiming) -> RenderResult {
        pipeline.render(frame, overlay: overlay, for: vsync)
    }

    /// Blocks until the GPU finished every frame and Metal's threads finished with them; `false` on timeout.
    @discardableResult
    public func waitUntilIdle(timeoutMilliseconds: UInt64 = 1000) -> Bool {
        guard connection.submitter.waitUntilIdle(timeoutMilliseconds: timeoutMilliseconds) else { return false }
        // A frame without a feedback handler leaves no sign of when Metal's threads finish with it. They handle commits
        // in order, so an empty commit's handler marks the end of the earlier ones' work.
        let target = drained.value.load(ordering: .relaxed) + 1
        drainAllocator.reset()
        drainBuffers[0].beginCommandBuffer(allocator: drainAllocator)
        drainBuffers[0].endCommandBuffer()
        let drained = drained
        drainOptions.addFeedbackHandler { _ in drained.value.wrappingAdd(1, ordering: .releasing) }
        connection.submitter.queue.commit(drainBuffers, options: drainOptions)
        let deadline = ContinuousClock.now + .milliseconds(timeoutMilliseconds)
        while drained.value.load(ordering: .acquiring) < target {
            guard ContinuousClock.now < deadline else { return false }
            sched_yield()
        }
        return true
    }

    /// `render` calls that drew nothing. Not read through `DisplayConnection.statistics`, which would measure every frame.
    public var framesSkipped: UInt64 { connection.submitter.statistics.snapshot().framesSkipped }
}

/// One IOSurface-backed target, drawn by every frame; reports no presentation.
// @unchecked Sendable: `texture` is set in `prepare`, before any frame, and only read after.
private final class UnreportedTarget: MetalPresenter, @unchecked Sendable {
    let target: DisplayTarget
    private let pixelFormat: DisplayPixelFormat
    private var texture: (any MTLTexture)?

    init(size: PixelSize, pixelFormat: DisplayPixelFormat) {
        target = DisplayTarget(size: size, refreshRateRange: 60...60)
        self.pixelFormat = pixelFormat
    }

    var frameCompletion: FrameSubmitter.Completion? { nil }

    func prepare(device: any MTLDevice) throws(MetalError) -> any MTLResidencySet {
        let size = target.size
        let made = try SurfaceTexture.makeTexture(
            device: device,
            surface: SurfaceTexture.makeSurface(size: size, pixelFormat: pixelFormat, counted: false),
            size: size,
            pixelFormat: pixelFormat,
            counted: false
        )
        let residency = try SurfaceTexture.makeResidencySet(device: device, label: "Flow probe target")
        residency.addAllocation(made)
        residency.commit()
        texture = made
        return residency
    }

    func currentDestination() -> RenderDestination? {
        texture.map { RenderDestination(texture: $0, drawable: nil) }
    }

    func willCommit(_: RenderDestination, frame _: VideoFrame, at _: HostTime) {}

    func startVSync() {}

    func stopVSync() {}

    func setFrameRateRange(_: FrameRateRange) {}

    func apply(_: DisplayPlan.Output) {}
}

/// GPU time of a plan's passes, for the ShaderBench report (docs/benchmark.md#shader): `frame` drawn into an IOSurface
/// target of the plan's output, like a drawable, `count` times per command buffer, one frame after another.
@_spi(Benchmark) public final class ShaderProbe {
    private var encoder: DisplayEncoder
    /// With `redraws`, the frame's identity, so every frame after the first runs only `DisplayPlan.redrawPasses`.
    private let frameKey: DisplayEncoder.FrameKey?
    private var keptOutputWritten = false
    private let queue: any MTL4CommandQueue
    private let allocator: any MTL4CommandAllocator
    private let commandBuffer: any MTL4CommandBuffer
    private let bindings: DisplayEncoder.Bindings
    private let residency: any MTLResidencySet
    private let event: any MTLSharedEvent
    private let source: SourceTextures
    private let overlay: DisplayEncoder.Overlay?
    private let surface: IOSurfaceRef
    private let target: any MTLTexture
    private let gpuTime = GPUTime()
    private var submitted: UInt64 = 0

    /// Seconds of GPU time of the last `run`, written on a Metal feedback thread.
    private final class GPUTime: @unchecked Sendable {
        let lock = NSLock()
        var seconds: Double = 0
        var error: String?
    }

    /// Passes of the plan per frame, or with `redraws` per redraw.
    public var passes: Int { frameKey == nil ? encoder.passCount : encoder.redrawPassCount }

    /// The target, as the last `run` left it; the caller reads it back, which modules may not
    /// (docs/benchmark.md#zero-copy).
    public var output: RenderedImage {
        RenderedImage(contents: surface, size: PixelSize(width: target.width, height: target.height), byteCount: IOSurfaceGetAllocSize(surface))
    }

    /// `nodes` and `states`: `DisplayGraph.Compiled.nodes` and `states`. With `redraws`, the first frame draws `frame` and
    /// every later one redraws `overlay` on the kept `OUTPUT` (ADR 25), which needs a plan with `redrawPasses`.
    public init(
        _ plan: DisplayPlan,
        nodes: [any ShaderNode],
        states: [(any NodeState)?],
        frame: VideoFrame,
        overlay: OverlayFrame?,
        redraws: Bool = false
    ) throws {
        if redraws, plan.redrawPasses.isEmpty { throw MetalError.unsupportedPlan("no redrawPasses") }
        let context = try Metal4Context()
        let device = context.device
        let pool = PassMemoryPool(device: device, framesInFlight: 1)
        encoder = try DisplayEncoder(plan, context: context, nodes: nodes, states: states, pool: pool)
        frameKey = redraws ? DisplayEncoder.FrameKey(frame) : nil
        let residencyDescriptor = MTLResidencySetDescriptor()
        residencyDescriptor.label = "Flow ShaderProbe"
        guard let queue = device.makeMTL4CommandQueue(),
              let allocator = device.makeCommandAllocator(),
              let commandBuffer = device.makeCommandBuffer(),
              let uniforms = device.makeBuffer(length: DisplayEncoder.uniformStride, options: .storageModeShared),
              let residency = try? device.makeResidencySet(descriptor: residencyDescriptor),
              let event = device.makeSharedEvent(),
              let frameSurface = CVPixelBufferGetIOSurface(frame.pixelBuffer)?.takeUnretainedValue(),
              let source = SourceTextures.make(frameSurface, of: frame.pixelBuffer, device: device, descriptor: SourceTextures.makeDescriptor())
        else { throw MetalError.commandQueueCreation }
        let size = plan.output.size
        surface = try SurfaceTexture.makeSurface(size: size, pixelFormat: plan.output.pixelFormat, counted: false)
        target = try SurfaceTexture.makeTexture(device: device, surface: surface, size: size, pixelFormat: plan.output.pixelFormat, counted: false)
        self.overlay = try overlay.map { overlay throws(MetalError) in
            guard let surface = CVPixelBufferGetIOSurface(overlay.image)?.takeUnretainedValue(),
                  let texture = OverlayTexture.make(surface, of: overlay.image, device: device, descriptor: OverlayTexture.makeDescriptor())
            else { throw .commandQueueCreation }
            return DisplayEncoder.Overlay(texture: texture.texture, frame: overlay)
        }
        residency.addAllocation(uniforms)
        residency.addAllocation(target)
        source.forEach { residency.addAllocation($0) }
        if let texture = self.overlay?.texture { residency.addAllocation(texture) }
        residency.commit()
        queue.addResidencySet(residency)
        self.queue = queue
        self.allocator = allocator
        self.commandBuffer = commandBuffer
        self.residency = residency
        self.event = event
        self.source = source
        bindings = try DisplayEncoder.Bindings(table: DisplayEncoder.makeArgumentTable(device: device), uniforms: uniforms, offset: 0)
    }

    deinit {
        _ = event.wait(untilSignaledValue: submitted, timeoutMS: 5000)
    }

    /// Draws the frame `count` times in one command buffer and waits; GPU seconds per frame.
    public func run(frames count: Int) throws -> Double {
        allocator.reset()
        commandBuffer.beginCommandBuffer(allocator: allocator)
        if let memory = encoder.resources?.memory { commandBuffer.useResidencySet(memory.residencySet) }
        for index in 0..<count {
            do {
                try encodeFrame(waitsForPrevious: index > 0)
            } catch {
                commandBuffer.endCommandBuffer()
                throw error
            }
        }
        commandBuffer.endCommandBuffer()
        let options = MTL4CommitOptions()
        let gpuTime = gpuTime
        options.addFeedbackHandler { feedback in
            gpuTime.lock.withLock {
                gpuTime.seconds = feedback.gpuEndTime - feedback.gpuStartTime
                gpuTime.error = feedback.error.map { String(describing: $0) }
            }
        }
        queue.commit([commandBuffer], options: options)
        submitted += 1
        queue.signalEvent(event, value: submitted)
        guard event.wait(untilSignaledValue: submitted, timeoutMS: 10_000) else { throw MetalError.timedOut }
        // The feedback handler may run after the event.
        for _ in 0..<1000 {
            let (seconds, error) = gpuTime.lock.withLock { (gpuTime.seconds, gpuTime.error) }
            if let error { throw MetalError.gpuFailed(error) }
            if seconds > 0 {
                gpuTime.lock.withLock { gpuTime.seconds = 0 }
                return seconds / Double(count)
            }
            usleep(100)
        }
        throw MetalError.timedOut
    }

    /// One frame into `commandBuffer`.
    private func encodeFrame(waitsForPrevious: Bool) throws(MetalError) {
        // A one-pass plan waits for nothing, so frames would overlap and measure throughput, while a multi-pass
        // plan waits for the frame before; every frame waits, so cases compare.
        if waitsForPrevious {
            guard let barrier = commandBuffer.makeComputeCommandEncoder() else { throw .encoderCreation }
            barrier.barrier(afterQueueStages: .dispatch, beforeStages: .dispatch, visibilityOptions: .device)
            barrier.endEncoding()
        }
        guard let encoded = encoder.encode(
            source, frame: frameKey, overlay: overlay, into: target, commandBuffer: commandBuffer, bindings: bindings
        ) else { throw .encoderCreation }
        // With `redraws`, only the first frame may draw in full: it writes the kept OUTPUT the redraws read.
        if frameKey != nil, !encoded.redraw, keptOutputWritten { throw .unsupportedPlan("did not redraw") }
        keptOutputWritten = true
    }
}

/// `connection.statistics.framesSkipped` without the read, which makes it time every frame and pass for a while; `nil`
/// for another runtime's connection.
@_spi(Benchmark) public func unreadFramesSkipped(_ connection: any DisplayConnection) -> UInt64? {
    (connection as? Metal4DisplayConnection)?.submitter.statistics.snapshot().framesSkipped
}

/// Blocks until the frame of `pipeline` timed per pass, if any, is resolved, so the next frame can be timed
/// (`DisplayPassTimer`); `false` on timeout.
@_spi(Benchmark) public func waitUntilPassesResolved(_ pipeline: any DisplayPipeline, timeoutMilliseconds: UInt64 = 1000) -> Bool {
    guard let timer = (pipeline as? Metal4DisplayPipeline)?.passTimer else { return true }
    let deadline = ContinuousClock.now + .milliseconds(timeoutMilliseconds)
    while timer.isTiming {
        guard ContinuousClock.now < deadline else { return false }
        sched_yield()
    }
    return true
}
#endif
