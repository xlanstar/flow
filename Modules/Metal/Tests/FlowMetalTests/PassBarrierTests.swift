@testable import FlowMetal
import FlowMedia
import FlowModuleAPI
import Metal
import Testing

extension Metal4Tests {
    @Suite("Pass barriers: a pass waits only for the passes it depends on")
    struct PassBarrierTests {
        static func heap(_ range: Range<Int>) -> PassAccess.Memory { .heap(range) }

        @Test("One pass waits for nothing")
        func onePass() {
            #expect(DisplayEncoder.barriers([PassAccess(reads: [Self.heap(0..<64)], writes: [.target])]) == [false])
        }

        @Test("Passes reading the same memory and writing apart run together")
        func independent() {
            let passes = [
                PassAccess(reads: [Self.heap(0..<64)], writes: [Self.heap(64..<128)]),
                PassAccess(reads: [Self.heap(0..<64)], writes: [Self.heap(128..<192)]),
            ]
            #expect(DisplayEncoder.barriers(passes) == [false, false])
        }

        @Test("Reading what a pass wrote, or writing what one read or wrote, waits")
        func hazards() {
            let write = PassAccess(reads: [], writes: [Self.heap(0..<64)])
            let read = PassAccess(reads: [Self.heap(0..<64)], writes: [Self.heap(64..<128)])
            #expect(DisplayEncoder.barriers([write, read]) == [false, true])
            #expect(DisplayEncoder.barriers([read, write]) == [false, true])
            #expect(DisplayEncoder.barriers([write, write]) == [false, true])
            let target = PassAccess(reads: [], writes: [.target])
            #expect(DisplayEncoder.barriers([target, target]) == [false, true])
        }

        @Test("A texture placed over memory another used since the barrier waits; one beside it does not")
        func aliasing() {
            let first = PassAccess(reads: [], writes: [Self.heap(0..<100)])
            #expect(DisplayEncoder.barriers([first, PassAccess(reads: [], writes: [Self.heap(50..<150)])]) == [false, true])
            #expect(DisplayEncoder.barriers([first, PassAccess(reads: [], writes: [Self.heap(100..<200)])]) == [false, false])
            #expect(DisplayEncoder.barriers([first, PassAccess(reads: [], writes: [.target])]) == [false, false])
        }

        @Test("A barrier waits for every pass before it, so later passes compare only with the passes after it")
        func barrierClearsWhatCame() {
            let first = Self.heap(0..<64), second = Self.heap(64..<128), third = Self.heap(128..<192)
            let passes = [
                PassAccess(reads: [], writes: [first]),
                PassAccess(reads: [first], writes: [third]),
                PassAccess(reads: [], writes: [second]),
                PassAccess(reads: [second], writes: [.target]),
                // Overwrites what pass 1 read, before the barrier at pass 3.
                PassAccess(reads: [], writes: [first]),
            ]
            #expect(DisplayEncoder.barriers(passes) == [false, true, false, true, false])
        }

        static let size = PixelSize(width: 32, height: 16)
        static let color = YCbCr(y: 81, cb: 90, cr: 240)
        static let left = DisplayTextureName("LEFT")
        static let right = DisplayTextureName("RIGHT")
        static let joined = DisplayTextureName("JOINED")

        /// The source to `MAIN`, then two nodes from `MAIN` to `LEFT` and `RIGHT`; with `joined`, a third from `LEFT`
        /// binding `RIGHT` to `JOINED`, then `JOINED` to the target, else `RIGHT` to the target and `LEFT` read by none.
        static func forked(joined: Bool) -> DisplayPlan {
            var plan = makePlan(source: size, format: .nv12, color: .bt709, output: size)
            var last = plan.fused()
            var passes: [DisplayPass] = [
                .fused(FusedPass(fetch: last.fetch, output: .texture(.main))),
                .node(NodePass(node: .init(index: 0, id: "invert"), input: .main, output: .texture(left))),
                .node(NodePass(node: .init(index: 1, id: "invert"), input: .main, output: .texture(right))),
            ]
            var names = [DisplayTextureName.main, left, right]
            if joined {
                passes.append(.node(NodePass(node: .init(index: 2, id: "invert"), input: left, output: .texture(Self.joined), bindings: [right])))
                names.append(Self.joined)
            }
            last.fetch = .texture(joined ? Self.joined : right)
            passes.append(.fused(last))
            plan.passes = passes
            plan.textures = names.map { DisplayTexture(name: $0, size: size, pixelFormat: .rgba16Float) }
            return plan
        }

        @Test("Two nodes reading MAIN run together; the pass joining them waits, and draws as in order")
        func forkedPlan() throws {
            let plan = Self.forked(joined: true)
            let harness = try Harness(plan, nodes: MultiPassTests.nodes(3))
            #expect(harness.pipeline.encoder.barriers == [false, true, false, true, true])

            let buffer = try makePixelBuffer(.nv12, range: .limited, size: Self.size) { _, _ in Self.color }
            MultiPassTests.render(harness, buffer)
            // Inverted into LEFT, and again into JOINED.
            let video = expectedRGB(Self.color, matrix: .bt709, range: .limited, bitDepth: 8, outputBits: 8)
            #expect(readPixel(harness.presenter, x: 16, y: 8).isClose(to: video, tolerance: 1))
        }

        @Test("A node writing over memory another node of its level wrote waits for it")
        func aliasedPlan() throws {
            let plan = Self.forked(joined: false)
            let harness = try Harness(plan, nodes: MultiPassTests.nodes(2))
            let resources = try #require(harness.pipeline.encoder.resources)
            // LEFT lives only in its pass, so RIGHT takes its memory.
            #expect(resources.textures[1].heapOffset == resources.textures[2].heapOffset)
            #expect(harness.pipeline.encoder.barriers == [false, true, true, true])
        }

        @Test("A chain waits before every pass; a redraw and one pass wait for nothing")
        func chainAndRedraw() throws {
            let chain = MultiPassPlans.main(overlaid(makePlan(source: Self.size, format: .nv12, color: .bt709, output: Self.size)), nodes: 2)
            #expect(chain.writesOutput)
            let harness = try Harness(chain, nodes: MultiPassTests.nodes(2))
            #expect(harness.pipeline.encoder.barriers == [false, true, true, true])
            #expect(harness.pipeline.encoder.redrawBarriers == [false])

            let single = try Harness(makePlan(source: Self.size, format: .nv12, color: .bt709, output: Self.size))
            #expect(single.pipeline.encoder.barriers == [false])
            #expect(single.pipeline.encoder.redrawBarriers.isEmpty)
        }
    }
}
