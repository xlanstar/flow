@_spi(Benchmark) @testable import FlowMetal
import CoreVideo
import FlowDiagnostics
import FlowMedia
import FlowModuleAPI
import Foundation
import IOSurface
import Metal
import Testing

/// Holds the queue's later work until `open()`, so frames stay in flight deterministically.
final class GPUGate: Sendable {
    let event: any MTLSharedEvent

    init(_ submitter: FrameSubmitter) throws {
        event = try #require(submitter.context.device.makeSharedEvent())
        submitter.queue.waitForEvent(event, value: 1)
    }

    func open() { event.signaledValue = 1 }
}

extension Metal4Tests {
    @Suite("Zero-copy, in-flight, lifecycle, pass count")
    struct SubmissionTests {
        static let size = PixelSize(width: 64, height: 32)
        static let color = ColorInfo.bt709

        static func plan() -> DisplayPlan {
            makePlan(source: size, format: .nv12, color: color, output: PixelSize(width: 128, height: 64))
        }

        /// A pool like VideoToolbox's: IOSurface-backed, at most `limit` buffers outstanding.
        static func makePool(limit: Int) throws -> CVPixelBufferPool {
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: VideoPixelFormat.nv12.cvPixelFormat(range: .limited),
                kCVPixelBufferWidthKey: size.width,
                kCVPixelBufferHeightKey: size.height,
                kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
                kCVPixelBufferMetalCompatibilityKey: true,
            ]
            var pool: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: limit] as CFDictionary, attributes as CFDictionary, &pool)
            return try #require(pool)
        }

        /// `nil` when the pool already has `limit` buffers outstanding.
        static func takeBuffer(from pool: CVPixelBufferPool, limit: Int) -> CVPixelBuffer? {
            var buffer: CVPixelBuffer?
            let aux = [kCVPixelBufferPoolAllocationThresholdKey: limit] as CFDictionary
            let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, aux, &buffer)
            return status == kCVReturnSuccess ? buffer : nil
        }

        static func buffers(_ count: Int) throws -> [CVPixelBuffer] {
            try (0..<count).map { index in
                try makePixelBuffer(.nv12, range: .limited, size: size) { _, _ in YCbCr(y: 16 + index * 40, cb: 128, cr: 128) }
            }
        }

        @Test("Sampled textures are views of the decoder's IOSurface")
        func textureIsIOSurfaceView() throws {
            let harness = try Harness(Self.plan())
            let buffer = try Self.buffers(1)[0]
            let submitter = harness.submitter
            let slot = try #require(submitter.acquireSlot())
            let source = try #require(submitter.textures(for: buffer, slot: slot))
            submitter.abandon(slot)

            let surface = try #require(CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue())
            #expect(source.areViews(of: surface))
            #expect((0..<source.count).map { source[$0].iosurfacePlane } == [0, 1])
            #expect(submitter.statistics.snapshot().surfaceMismatches == 0)
        }

        @Test("Steady state creates no textures: cache hit for every recycled surface")
        func steadyStateCreatesNothing() throws {
            let harness = try Harness(Self.plan())
            let buffers = try Self.buffers(4)
            for buffer in buffers {
                harness.renderAndWait(makeFrame(buffer, color: Self.color))
            }
            #expect(harness.submitter.residency.cachedSurfaceCount == buffers.count)

            let created = harness.submitter.residency.texturesCreated
            let before = FlowMetrics.snapshot()
            let frames = 40
            for index in 0..<frames {
                harness.renderAndWait(makeFrame(buffers[index % buffers.count], color: Self.color, pts: Int64(index)))
            }
            let delta = FlowMetrics.snapshot() - before

            #expect(harness.submitter.residency.cachedSurfaceCount == buffers.count)
            #expect(harness.submitter.residency.texturesCreated == created)
            let statistics = harness.connection.statistics
            let bytes = buffers.compactMap { CVPixelBufferGetIOSurface($0)?.takeUnretainedValue() }.map(IOSurfaceGetAllocSize).reduce(0, +)
            #expect(statistics.decodedSurfaces == buffers.count)
            #expect(statistics.maxDecodedSurfaces == buffers.count)
            #expect(bytes > 0 && statistics.decodedSurfaceBytes == bytes, "Each surface once, not once per plane")
            #expect(delta.surfaceAlloc == 0)
            #expect(delta.poolMiss == 0)
            #expect(delta.cpuPixelAccess == 0)
            #expect(delta.gpuCopy == 0)
            #expect(delta.commandBufferSubmit == (FlowMetrics.isEnabled ? UInt64(frames) : 0))
        }

        @Test("FlowMetrics counts a miss and two textures per new surface", .enabled(if: FlowMetrics.isEnabled, "Needs the Metrics trait"))
        func missesAreCounted() throws {
            let harness = try Harness(Self.plan())
            let before = FlowMetrics.snapshot()
            for buffer in try Self.buffers(3) {
                harness.renderAndWait(makeFrame(buffer, color: Self.color))
            }
            let delta = FlowMetrics.snapshot() - before
            #expect(delta.poolMiss == 3)
            #expect(delta.surfaceAlloc == 6)
            #expect(delta.commandBufferSubmit == 3)
        }

        @Test("At most three frames in flight; extra renders are skipped, never blocked")
        func inFlightIsBounded() throws {
            let harness = try Harness(Self.plan())
            let submitter = harness.submitter
            let connection = harness.connection
            let buffers = try Self.buffers(4)
            let gate = try GPUGate(submitter)
            defer { gate.open() }
            let before = connection.statistics

            for index in 0..<10 {
                harness.pipeline.render(makeFrame(buffers[index % buffers.count], color: Self.color), overlay: nil, for: vsync())
                #expect(submitter.framesInFlight <= FrameSubmitter.maxFramesInFlight)
            }
            let after = connection.statistics
            #expect(submitter.framesInFlight == FrameSubmitter.maxFramesInFlight)
            #expect(after.framesSubmitted - before.framesSubmitted == 3)
            #expect(after.framesSkipped - before.framesSkipped == 7)
            #expect(after.maxInFlight <= FrameSubmitter.maxFramesInFlight)

            gate.open()
            #expect(submitter.waitUntilIdle())
            #expect(submitter.framesInFlight == 0)
        }

        @Test("The decoder's buffer is held until the GPU finishes reading it")
        func pixelBufferHeldUntilCompletion() throws {
            let harness = try Harness(Self.plan())
            let submitter = harness.submitter
            let pool = try Self.makePool(limit: 1)
            let gate = try GPUGate(submitter)
            defer { gate.open() }

            let surfaceID: IOSurfaceID
            do {
                let buffer = try #require(Self.takeBuffer(from: pool, limit: 1))
                surfaceID = try IOSurfaceGetID(#require(CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue()))
                fill(buffer, format: .nv12) { _, _ in YCbCr(y: 128, cb: 128, cr: 128) }
                harness.pipeline.render(makeFrame(buffer, color: Self.color), overlay: nil, for: vsync())
            }
            // The only buffer is still out: the in-flight frame holds it, so the decoder cannot reuse it.
            #expect(Self.takeBuffer(from: pool, limit: 1) == nil)

            gate.open()
            #expect(submitter.waitUntilIdle())
            // Completed slots are reclaimed on the next acquire.
            _ = submitter.acquireSlot()
            let recycled = try #require(Self.takeBuffer(from: pool, limit: 1))
            // The cached texture does not mark the surface in use: the pool recycles it, so the cache keeps hitting.
            #expect(try IOSurfaceGetID(#require(CVPixelBufferGetIOSurface(recycled)?.takeUnretainedValue())) == surfaceID)
        }

        @Test("Releasing a pipeline does not wait for the GPU; its connection keeps the resources")
        func pipelineReleaseDoesNotWait() throws {
            let plan = Self.plan()
            let harness = try Harness(plan)
            let submitter = harness.submitter
            let gate = try GPUGate(submitter)
            defer { gate.open() }

            var pipeline: (any DisplayPipeline)? = try harness.connection.makePipeline(plan, nodes: [])
            let frame = try makeFrame(Self.buffers(1)[0], color: Self.color)
            pipeline?.render(frame, overlay: nil, for: vsync())
            let start = ContinuousClock.now
            pipeline = nil
            let elapsed = ContinuousClock.now - start

            #expect(elapsed < .milliseconds(50), "Released after \(elapsed)")
            #expect(submitter.framesInFlight == 1)
            gate.open()
            #expect(submitter.waitUntilIdle())
        }

        @Test("Releasing the connection waits for the GPU before freeing resources")
        func releaseWaitsForGPU() throws {
            let pool = try Self.makePool(limit: 1)
            var harness: Harness? = try Harness(Self.plan())
            weak let submitter = harness?.submitter
            let gate = try GPUGate(#require(submitter))
            defer { gate.open() }

            do {
                let buffer = try #require(Self.takeBuffer(from: pool, limit: 1))
                harness?.pipeline.render(makeFrame(buffer, color: Self.color), overlay: nil, for: vsync())
            }
            let delay = 0.1
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) { gate.open() }
            let start = ContinuousClock.now
            harness = nil
            let elapsed = ContinuousClock.now - start

            #expect(submitter == nil)
            #expect(elapsed >= .milliseconds(50), "deinit returned after \(elapsed) without waiting for the GPU")
            #expect(Self.takeBuffer(from: pool, limit: 1) != nil)
        }

        @Test("Releasing idle resources waits for the frames in flight, then drops every frame and cached texture")
        func releaseIdleWaitsThenDropsEverything() throws {
            let harness = try Harness(Self.plan())
            let submitter = harness.submitter
            let pool = try Self.makePool(limit: 1)
            let gate = try GPUGate(submitter)
            defer { gate.open() }

            let source: SourceTextures
            do {
                let buffer = try #require(Self.takeBuffer(from: pool, limit: 1))
                harness.pipeline.render(makeFrame(buffer, color: Self.color), overlay: nil, for: vsync())
                // Also a lookup for a frame then skipped, never committed.
                let slot = try #require(submitter.acquireSlot())
                source = try #require(submitter.textures(for: buffer, slot: slot))
                submitter.abandon(slot)
            }
            #expect(submitter.residency.set.containsAllocation(source[0]))
            let delay = 0.1
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) { gate.open() }
            let start = ContinuousClock.now
            harness.connection.releaseIdleResources()
            let elapsed = ContinuousClock.now - start

            #expect(elapsed >= .milliseconds(50), "Returned after \(elapsed) without waiting for the GPU")
            #expect(submitter.framesInFlight == 0)
            #expect(submitter.residency.cachedSurfaceCount == 0)
            #expect(!submitter.residency.set.containsAllocation(source[0]) && !submitter.residency.set.containsAllocation(source[1]))
            let statistics = harness.connection.statistics
            #expect(statistics.decodedSurfaces == 0 && statistics.decodedSurfaceBytes == 0)
            #expect(statistics.maxDecodedSurfaces == 1)
            // The slot gave the decoder's buffer back.
            #expect(Self.takeBuffer(from: pool, limit: 1) != nil)
        }

        @Test("After the wait times out, what a frame still in flight reads stays")
        func releaseIdleKeepsFramesInFlight() throws {
            let harness = try Harness(Self.plan())
            let submitter = harness.submitter
            let buffers = try Self.buffers(2)
            harness.renderAndWait(makeFrame(buffers[0], color: Self.color))
            let gate = try GPUGate(submitter)
            defer { gate.open() }
            harness.pipeline.render(makeFrame(buffers[1], color: Self.color, pts: 1), overlay: nil, for: vsync())

            submitter.releaseIdle(timeoutMilliseconds: 10)
            #expect(submitter.framesInFlight == 1)
            #expect(submitter.residency.cachedSurfaceCount == 1)
            #expect(harness.connection.statistics.decodedSurfaces == 1)

            gate.open()
            submitter.releaseIdle()
            #expect(submitter.residency.cachedSurfaceCount == 0)
        }

        @Test("Encoded passes equal the plan's pass count (docs/benchmark.md#pass-count)")
        func passCountMatchesPlan() throws {
            let plan = Self.plan()
            let harness = try Harness(plan)
            let before = harness.connection.statistics
            let buffer = try Self.buffers(1)[0]
            for _ in 0..<5 {
                harness.renderAndWait(makeFrame(buffer, color: Self.color))
            }
            let after = harness.connection.statistics

            #expect(harness.pipeline.lastEncodedPassCount == plan.passes.count)
            #expect(after.lastPassCount == plan.passes.count)
            #expect(after.passesEncoded - before.passesEncoded == UInt64(5 * plan.passes.count))
        }

        /// docs/architecture/rendering.md#how-window-size-affects-scaling
        @Test("A drawable of another size or format than the plan's output is skipped, to be drawn again")
        @MainActor
        func skipsDrawablesOfAnotherPlan() throws {
            let plan = Self.plan()
            let buffer = try Self.buffers(1)[0]
            var larger = plan.output.size
            larger.width += 2
            let resized = try Harness(plan, drawable: larger)
            #expect(resized.pipeline.render(makeFrame(buffer, color: Self.color), overlay: nil, for: vsync()) == .deferred)
            #expect(resized.connection.statistics.framesSubmitted == 0)
            #expect(resized.connection.statistics.framesSkipped == 1)

            let reformatted = try Harness(plan)
            reformatted.presenter.apply(DisplayPlan.Output(size: plan.output.size, pixelFormat: .rgb10a2Unorm, color: plan.output.color))
            #expect(reformatted.pipeline.render(makeFrame(buffer, color: Self.color), overlay: nil, for: vsync()) == .deferred)
            #expect(reformatted.connection.statistics.framesSubmitted == 0)

            let matching = try Harness(plan)
            #expect(matching.pipeline.render(makeFrame(buffer, color: Self.color), overlay: nil, for: vsync()) == .committed)
            matching.submitter.waitUntilIdle()
        }

        @Test("Each connection counts only its own frames")
        func statisticsArePerConnection() throws {
            let harness = try Harness(Self.plan())
            let other = try connect(harness.runtime, OffscreenPresenter(size: Self.plan().output.size))
            try harness.renderAndWait(makeFrame(Self.buffers(1)[0], color: Self.color))
            #expect(harness.connection.statistics.framesSubmitted == 1)
            #expect(other.statistics == DisplayCounters())
        }

        @Test("GPU time is reported for every committed frame, not only each slot's first")
        func gpuTimeIsReported() async throws {
            let harness = try Harness(Self.plan())
            let connection = harness.connection
            let before = connection.statistics
            let frame = try makeFrame(Self.buffers(1)[0], color: Self.color)
            let frames = FrameSubmitter.maxFramesInFlight * 3
            for _ in 0..<frames { harness.renderAndWait(frame) }

            // Feedback handlers run on a Metal thread shortly after the event signals.
            var after = connection.statistics
            for _ in 0..<100 where after.gpuFrames - before.gpuFrames < UInt64(frames) {
                try await Task.sleep(for: .milliseconds(10))
                after = connection.statistics
            }
            #expect(after.gpuFrames - before.gpuFrames >= UInt64(frames))
            #expect(after.gpuErrors == before.gpuErrors)
            #expect(after.lastGPUTime > 0)
        }

        #if Metrics
        @Test("Without a presenter completion, GPU time is sampled unless the statistics are read")
        func gpuTimeIsSampled() throws {
            let probe = try SampledRenderProbe(Self.plan())
            let frame = try makeFrame(Self.buffers(1)[0], color: Self.color)
            func render(_ count: Int) {
                for _ in 0..<count {
                    probe.render(frame, overlay: nil, for: vsync())
                    #expect(probe.waitUntilIdle())
                }
            }
            let frames = Int(GPUTimingSampler.interval) * 2
            render(frames)
            let sampled = probe.connection.submitter.statistics.snapshot()
            #expect(sampled.framesSubmitted == UInt64(frames))
            #expect(sampled.gpuFrames == 2)
            #expect(sampled.lastGPUTime > 0)

            // A read measures the frames after it.
            _ = probe.connection.statistics
            render(3)
            let read = probe.connection.statistics
            #expect(read.gpuFrames == 5)
            #expect(read.gpuErrors == 0)
        }
        #endif
    }
}

/// Plans and nodes the runtime cannot run.
extension Metal4Tests.SubmissionTests {
    @Test("Rejects output colors and nodes it cannot run")
    func rejectsPlansItCannotRun() throws {
        let runtime = try Metal4DisplayRuntime(context: requireContext())
        let connection = try connect(runtime, OffscreenPresenter(size: Self.plan().output.size))
        // FlowGraph approximates DCI-P3 (docs/architecture/rendering.md#output-color); no layer color space names it.
        var dciP3 = Self.plan()
        dciP3.output.color = OutputColor(primaries: .smpte431, transfer: .bt709)
        #expect(throws: MetalError.self) { try connection.makePipeline(dciP3, nodes: []) }
        let plan = MultiPassPlans.main(Self.plan(), nodes: 1)
        #expect(throws: MetalError.self) { try connection.makePipeline(plan, nodes: [ForeignNode()]) }
        // Nodes are checked whatever the plan's passes; FlowGraph gives a one-pass plan none.
        #expect(throws: MetalError.self) { try connection.makePipeline(Self.plan(), nodes: [ForeignNode()]) }
    }
}

/// `DisplayEncoder` on its own, as `Metal4ImageRenderer` uses it.
extension Metal4Tests.SubmissionTests {
    @Test("One pass has no resources of its own: its uniforms go in the caller's slot region")
    func onePassUsesTheCallersRegion() throws {
        let context = try requireContext()
        let device = context.device
        let plan = Self.plan()
        let pool = PassMemoryPool(device: device, framesInFlight: FrameSubmitter.maxFramesInFlight)
        var encoder = try DisplayEncoder(plan, context: context, pool: pool)
        #expect(encoder.resources == nil)

        let buffer = try Self.buffers(1)[0]
        let surface = try #require(CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue())
        let source = try #require(SourceTextures.make(surface, of: buffer, device: device, descriptor: SourceTextures.makeDescriptor()))
        let size = plan.output.size
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: MTLPixelFormat(plan.output.pixelFormat),
            width: size.width,
            height: size.height,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead, .shaderWrite]
        let target = try #require(device.makeTexture(descriptor: descriptor))
        let uniforms = try #require(device.makeBuffer(length: DisplayEncoder.uniformStride * 2, options: .storageModeShared))
        let bindings = try DisplayEncoder.Bindings(
            table: DisplayEncoder.makeArgumentTable(device: device),
            uniforms: uniforms,
            offset: DisplayEncoder.uniformStride
        )
        let allocator = try #require(device.makeCommandAllocator())
        let commandBuffer = try #require(device.makeCommandBuffer())
        commandBuffer.beginCommandBuffer(allocator: allocator)
        let encoded = encoder.encode(source, overlay: nil, into: target, commandBuffer: commandBuffer, bindings: bindings)
        commandBuffer.endCommandBuffer()

        #expect(encoded?.passes == 1)
        let expected = withUnsafeBytes(of: encoder.program.uniforms(source)) { Array($0) }
        let written = UnsafeRawBufferPointer(start: uniforms.contents() + bindings.offset, count: expected.count)
        #expect(Array(written) == expected)
        let otherSlot = UnsafeRawBufferPointer(start: uniforms.contents(), count: DisplayEncoder.uniformStride)
        #expect(otherSlot.allSatisfy { $0 == 0 })
    }
}
