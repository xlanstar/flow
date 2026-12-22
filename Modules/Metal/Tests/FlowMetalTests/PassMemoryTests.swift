@_spi(Benchmark) @testable import FlowMetal
import CoreVideo
import FlowDiagnostics
import FlowMedia
import FlowModuleAPI
import Metal
import Testing

extension Metal4Tests {
    @Suite("Pass memory: a connection's multi-pass pipelines share it")
    struct PassMemoryTests {
        static let size = PixelSize(width: 32, height: 16)
        static let color = YCbCr(y: 81, cb: 90, cr: 240)

        static let source = PixelSize(width: 64, height: 64)
        static let larger = PixelSize(width: 128, height: 128)

        /// `nodes` inverts at `main` of a `source` frame; MAIN and the MAIN<n> it writes are `source` sized.
        static func plan(nodes: Int, source: PixelSize = Self.source) -> DisplayPlan {
            MultiPassPlans.main(makePlan(source: source, format: .nv12, color: .bt709, output: size), nodes: nodes)
        }

        static func frame(source: PixelSize = Self.source, pts: Int64 = 0) throws -> VideoFrame {
            try makeFrame(makePixelBuffer(.nv12, range: .limited, size: source) { _, _ in color }, color: .bt709, pts: pts)
        }

        @Test("A plan reuses the heap and the uniforms while they fit and are at most twice its need; one pass needs none")
        func reuse() throws {
            let harness = try Harness(Self.plan(nodes: 1), nodes: MultiPassTests.nodes(1))
            let connection = harness.connection
            let pool = connection.passMemory
            let first = try #require(pool.memory)

            // The same textures, as a color adjustment makes.
            _ = try connection.makePipeline(Self.plan(nodes: 1), nodes: MultiPassTests.nodes(1))
            #expect(pool.memory === first)

            // Another layout in the same heap (MAIN3 aliases MAIN), but a pass more than the uniforms hold.
            _ = try connection.makePipeline(Self.plan(nodes: 2), nodes: MultiPassTests.nodes(2))
            let second = try #require(pool.memory)
            #expect(second !== first)
            #expect(second.heap === first.heap)
            #expect(second.uniforms !== first.uniforms)

            // Four times the texels: a larger heap; back to a quarter of it: a smaller one.
            _ = try connection.makePipeline(Self.plan(nodes: 2, source: Self.larger), nodes: MultiPassTests.nodes(2))
            let larger = try #require(pool.memory)
            #expect(larger.heap !== second.heap)
            #expect(larger.uniforms === second.uniforms)
            _ = try connection.makePipeline(Self.plan(nodes: 2), nodes: MultiPassTests.nodes(2))
            #expect(try #require(pool.memory).heap !== larger.heap)

            _ = try connection.makePipeline(makePlan(source: Self.size, format: .nv12, color: .bt709, output: Self.size), nodes: [])
            #expect(pool.memory == nil)
        }

        @Test("A slot's uniform region of each pass is the same whatever the pipeline's pass count")
        func uniformRegions() throws {
            let harness = try Harness(Self.plan(nodes: 2), nodes: MultiPassTests.nodes(2))
            let four = try #require(harness.pipeline.encoder.resources)
            let made = try harness.connection.makePipeline(Self.plan(nodes: 1), nodes: MultiPassTests.nodes(1))
            let three = try #require((made as? Metal4DisplayPipeline)?.encoder.resources)
            #expect(three.uniforms === four.uniforms)

            let slots = 0..<FrameSubmitter.maxFramesInFlight
            func offset(_ resources: DisplayResources, slot: Int, pass: Int) -> Int {
                resources.uniformOffset(slotOffset: slot * DisplayEncoder.uniformStride, pass: pass)
            }
            for slot in slots {
                for pass in 0..<3 {
                    #expect(offset(three, slot: slot, pass: pass) == offset(four, slot: slot, pass: pass))
                }
            }
            let regions = slots.flatMap { slot in (0..<4).map { offset(four, slot: slot, pass: $0) } }
            #expect(Set(regions).count == regions.count)
            #expect(regions.allSatisfy { $0 + DisplayEncoder.uniformStride <= four.uniforms.length })
        }

        @Test("A 4K luma texture takes a quarter of the heap in one channel")
        func heapFollowsTheFormat() throws {
            let minimal = makePlan(source: PixelSize(width: 3840, height: 2160), format: .p010, color: .bt709, output: Self.size)
            func heapBytes(_ format: TextureFormat) throws -> Int {
                try DisplayResources.Layout(PlanePlans.luma(minimal, factor: 1, format: format), device: requireContext().device).heapBytes
            }
            let (one, four) = try (heapBytes(.r16Float), heapBytes(.rgba16Float))
            #expect(one >= 3840 * 2160 * 2)
            // Metal rounds up to its tiles and adds their compression metadata.
            #expect(one * 4 <= four + four / 50, "\(one) bytes against \(four)")
        }

        @Test("The kept OUTPUT is in the heap, clear of every texture of the table")
        func keptOutputInTheHeap() throws {
            let plan = MultiPassPlans.main(overlaid(makePlan(source: Self.size, format: .nv12, color: .bt709, output: Self.size)), nodes: 2)
            #expect(plan.writesOutput)
            let harness = try Harness(plan, nodes: MultiPassTests.nodes(2))
            let resources = try #require(harness.pipeline.encoder.resources)
            let kept = try #require(resources.keptOutput)
            #expect(kept.heap === resources.memory.heap)
            let range = kept.heapOffset..<(kept.heapOffset + kept.allocatedSize)
            #expect(resources.textures.allSatisfy { !range.overlaps($0.heapOffset..<($0.heapOffset + $0.allocatedSize)) })
        }

        @Test("A new pipeline draws in the heap while the old one's frame is still on the GPU")
        func overlappingPipelines() throws {
            let harness = try Harness(Self.plan(nodes: 1), nodes: MultiPassTests.nodes(1))
            let gate = try GPUGate(harness.submitter)
            try harness.pipeline.render(Self.frame(), overlay: nil, for: vsync())
            let old = try #require(harness.presenter.lastTarget?.iosurface)

            // MAIN3 at MAIN's place, which the old frame's node reads.
            let made = try harness.connection.makePipeline(Self.plan(nodes: 2), nodes: MultiPassTests.nodes(2))
            let resources = try #require((made as? Metal4DisplayPipeline)?.encoder.resources)
            #expect(resources.memory.heap === harness.pipeline.encoder.resources?.memory.heap)
            #expect(resources.textures[2].heapOffset == resources.textures[0].heapOffset)
            try made.render(Self.frame(pts: 1), overlay: nil, for: vsync())
            #expect(harness.submitter.framesInFlight == 2)
            gate.open()
            harness.submitter.waitUntilIdle()

            let video = expectedRGB(Self.color, matrix: .bt709, range: .limited, bitDepth: 8, outputBits: 8)
            #expect(readPixel(old, format: .bgra8Unorm, x: 16, y: 8).isClose(to: MultiPassTests.invert(video), tolerance: 1))
            #expect(readPixel(harness.presenter, x: 16, y: 8).isClose(to: video, tolerance: 1))
        }

        @Test("Memory drawn again before its retirement completes stays on the queue")
        func memoryBackBeforeRetirement() throws {
            let harness = try Harness(Self.plan(nodes: 1), nodes: MultiPassTests.nodes(1))
            let submitter = harness.submitter
            let gate = try GPUGate(submitter)
            try harness.pipeline.render(Self.frame(), overlay: nil, for: vsync())
            let first = try #require(submitter.residentMemory)

            // A larger heap's pipeline draws between two frames of the earlier one, as an earlier load's may.
            let larger = try harness.connection.makePipeline(Self.plan(nodes: 1, source: Self.larger), nodes: MultiPassTests.nodes(1))
            try larger.render(Self.frame(source: Self.larger, pts: 1), overlay: nil, for: vsync())
            #expect(submitter.retiredMemory.contains { $0.memory === first })
            try harness.pipeline.render(Self.frame(pts: 2), overlay: nil, for: vsync())
            #expect(submitter.residentMemory === first)
            #expect(!submitter.retiredMemory.contains { $0.memory === first })
            #expect(submitter.framesInFlight == 3)
            gate.open()
            harness.submitter.waitUntilIdle()

            let video = expectedRGB(Self.color, matrix: .bt709, range: .limited, bitDepth: 8, outputBits: 8)
            #expect(readPixel(harness.presenter, x: 16, y: 8).isClose(to: MultiPassTests.invert(video), tolerance: 1))
        }

        @Test("Pass memory is resident on the queue from the first frame that uses it until the last completes")
        func queueResidency() throws {
            let context = try requireContext()
            let runtime = Metal4DisplayRuntime(context: context)
            let presenter = OffscreenPresenter(size: Self.size, pixelFormat: .bgra8Unorm)
            let connection = try connect(runtime, presenter)
            let submitter = connection.submitter
            var pipeline: (any DisplayPipeline)? = try connection.makePipeline(Self.plan(nodes: 1), nodes: MultiPassTests.nodes(1))
            weak let first = connection.passMemory.memory
            #expect(submitter.residentMemory == nil)
            let gate = try GPUGate(submitter)
            try pipeline?.render(Self.frame(), overlay: nil, for: vsync())
            #expect(submitter.residentMemory === first)

            // A larger heap: as on the Render thread, the new pipeline replaces the old while its frame is in flight.
            pipeline = try connection.makePipeline(Self.plan(nodes: 1, source: Self.larger), nodes: MultiPassTests.nodes(1))
            weak let second = connection.passMemory.memory
            #expect(second !== first)
            try pipeline?.render(Self.frame(source: Self.larger, pts: 1), overlay: nil, for: vsync())
            #expect(submitter.residentMemory === second)
            #expect(first != nil, "Its last frame is in flight")
            gate.open()
            submitter.waitUntilIdle()
            if let slot = submitter.acquireSlot() { submitter.abandon(slot) }
            #expect(first == nil)

            pipeline = nil
            connection.releaseIdleResources()
            #expect(submitter.residentMemory == nil)
            #expect(connection.passMemory.memory == nil)
            #expect(second == nil)
        }

        // Catches a reused command buffer only under shader validation (scripts/test.sh), which then crashes or hangs.
        @Test("Every slot draws again once memory that was resident for its frames is freed")
        func drawsAfterRetiredMemoryIsFreed() throws {
            let context = try requireContext()
            let runtime = Metal4DisplayRuntime(context: context)
            let presenter = OffscreenPresenter(size: Self.size, pixelFormat: .bgra8Unorm)
            let connection = try connect(runtime, presenter)
            let submitter = connection.submitter
            var pipeline = try connection.makePipeline(Self.plan(nodes: 1), nodes: MultiPassTests.nodes(1))
            weak let first = connection.passMemory.memory
            for pts in 0..<Int64(FrameSubmitter.maxFramesInFlight) {
                #expect(try pipeline.render(Self.frame(pts: pts), overlay: nil, for: vsync()) == .committed)
                submitter.waitUntilIdle()
            }

            // A larger heap; the first is freed once it leaves the queue, while each slot's next frame is drawn.
            pipeline = try connection.makePipeline(Self.plan(nodes: 1, source: Self.larger), nodes: MultiPassTests.nodes(1))
            for pts in Int64(FrameSubmitter.maxFramesInFlight)..<Int64(3 * FrameSubmitter.maxFramesInFlight) {
                #expect(try pipeline.render(Self.frame(source: Self.larger, pts: pts), overlay: nil, for: vsync()) == .committed)
                submitter.waitUntilIdle()
            }
            #expect(first == nil)

            let video = expectedRGB(Self.color, matrix: .bt709, range: .limited, bitDepth: 8, outputBits: 8)
            #expect(readPixel(presenter, x: 16, y: 8).isClose(to: MultiPassTests.invert(video), tolerance: 1))
        }
    }
}
