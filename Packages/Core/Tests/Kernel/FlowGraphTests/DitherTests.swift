@testable import FlowGraph
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import Testing

/// `render.dither` (docs/architecture/rendering.md#built-in-steps).
struct DitherTests {
    static func input(
        _ format: VideoPixelFormat = .nv12,
        adjusted: Bool = false,
        dither: DitherChoice = .auto,
        headroom: Double = 1
    ) -> DisplayGraphInput {
        DisplayGraphInput(
            source: StreamSpec(
                size: PixelSize(width: 1920, height: 1080),
                pixelFormat: format,
                color: ColorInfo(range: .limited),
                geometry: .identity
            ),
            options: RenderOptions(adjustment: adjusted ? UserColorAdjustment(contrast: 20) : .neutral, dither: dither),
            outputSize: PixelSize(width: 1280, height: 720),
            headroom: headroom
        )
    }

    static func dither(_ input: DisplayGraphInput, nodes: [any RenderNode] = []) throws -> DisplayStep.Dither? {
        let plan = try DisplayGraph.compile(input, nodes: DisplayNodes(runtime: StubNode.runtime, nodes: nodes)).plan
        return plan.passes.last?.fused?.dither
    }

    @Test("auto: only where the picture has more precision than the drawable, so Minimal stays as is")
    func autoFollowsPrecision() throws {
        #expect(try Self.dither(Self.input()) == nil)
        #expect(try Self.dither(Self.input(.p010)) == nil, "10 bits into rgb10a2Unorm")
        #expect(try Self.dither(Self.input(adjusted: true)) == .init(bitDepth: 8))
        #expect(try Self.dither(Self.input(.p010, adjusted: true)) == .init(bitDepth: 10))
        // A scaler computes in half floats.
        #expect(try Self.dither(Self.input(), nodes: [StubNode.scaler()]) == .init(bitDepth: 8))
    }

    @Test("ordered dithers any fixed-point drawable; no never does")
    func explicitChoices() throws {
        #expect(try Self.dither(Self.input(dither: .ordered)) == .init(bitDepth: 8))
        #expect(try Self.dither(Self.input(.p010, dither: .ordered)) == .init(bitDepth: 10))
        #expect(try Self.dither(Self.input(adjusted: true, dither: .no)) == nil)
        #expect(DitherChoice("auto") == .auto && DitherChoice("no") == .no && DitherChoice("ordered") == .ordered)
        #expect(DitherChoice("fruit") == .node("fruit"))
    }

    @Test("Never into half floats")
    func notIntoFloat() throws {
        let pq = ColorInfo(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL, range: .limited)
        var input = Self.input(.p010, dither: .ordered, headroom: 4)
        input.source.color = pq
        input.options.toneMapper = .bt2390
        let plan = try DisplayGraph.compile(input).plan
        #expect(plan.output.pixelFormat == .rgba16Float)
        #expect(try Self.dither(input) == nil)
        // To SDR white the graph writes 10 bits.
        input.headroom = 1
        #expect(try Self.dither(input) == .init(bitDepth: 10))
    }

    @Test("auto adds no pass for the fallback after a node that ends the plan; ordered does")
    func autoAddsNoPass() throws {
        // In gamma light nothing built in follows the sharpener.
        let nodes = DisplayNodes(runtime: StubNode.runtime, nodes: [StubNode.scaler(), StubNode("sharpen", at: .scaled)])
        var input = Self.input()
        input.options.scaleLight = .gamma
        let auto = try DisplayGraph.compile(input, nodes: nodes)
        #expect(DisplayNodeTests.operations(auto.plan).last == ["sharpen"])
        input.options.dither = .ordered
        let ordered = try DisplayGraph.compile(input, nodes: nodes)
        #expect(DisplayNodeTests.operations(ordered.plan).last == ["dither"])
        #expect(ordered.plan.passes.count == auto.plan.passes.count + 1)
    }

    @Test("A dither node takes the hook where dither applies; ordered leaves nodes out")
    func nodes() throws {
        let fruit = StubNode("fruit", at: .dither)
        let adjusted = try DisplayGraph.compile(Self.input(adjusted: true), nodes: DisplayNodes(runtime: StubNode.runtime, nodes: [fruit]))
        #expect(DisplayNodeTests.nodeIDs(adjusted.plan) == ["fruit"])
        #expect(adjusted.plan.passes.last?.output == .target)

        let minimal = try DisplayGraph.compile(Self.input(), nodes: DisplayNodes(runtime: StubNode.runtime, nodes: [fruit]))
        #expect(try minimal.plan == DisplayGraph.compile(Self.input()).plan)
        #expect(minimal.skipped.map(\.reason) == ["nothing to dither"])

        let ordered = try DisplayGraph.compile(Self.input(dither: .ordered), nodes: DisplayNodes(runtime: StubNode.runtime, nodes: [fruit]))
        #expect(ordered.skipped.map(\.reason) == ["render.dither is not fruit"])
        #expect(try Self.dither(Self.input(dither: .ordered), nodes: [fruit]) == .init(bitDepth: 8))

        // A node that fails to bind falls back to ordered.
        let broken = StubNode("fruit", at: .dither) { _, _ in throw StubNode.Failure() }
        #expect(try Self.dither(Self.input(dither: .node("fruit")), nodes: [broken]) == .init(bitDepth: 8))
    }
}
