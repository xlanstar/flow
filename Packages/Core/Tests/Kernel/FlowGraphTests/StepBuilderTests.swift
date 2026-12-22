@testable import FlowGraph
import FlowMedia
import FlowModuleAPI
import Testing

/// `StepBuilder`: markers and nodes in hook order (docs/architecture/rendering.md#hook-points).
struct StepBuilderTests {
    static let size = PixelSize(width: 1920, height: 1080)
    static let input = NodeSpec(texture: TextureSpec(size: size, pixelFormat: .rgba16Float))
    static let yuv = LogicalStep(
        operation: .source(.init(chromaUpsample: nil, yuvToRGB: .init(matrix: .bt709, range: .limited, bitDepth: 8))),
        size: size
    )

    static func builder(_ nodes: [any RenderNode]?) -> StepBuilder {
        StepBuilder(
            scheduler: NodeScheduler(
                nodes.map { DisplayNodes(runtime: StubNode.runtime, nodes: $0) },
                nativeSize: size,
                scaledSize: PixelSize(width: 1280, height: 720),
                outputSize: PixelSize(width: 1280, height: 720),
                options: RenderOptions(),
                toneMapPeaks: nil
            ),
            spec: input
        )
    }

    @Test("A hook's marker comes before its nodes, each reading the spec the one before wrote")
    func hookPlacesItsNodesAfterTheMarker() {
        let doubled = NodeSpec(texture: TextureSpec(size: PixelSize(width: 3840, height: 2160), pixelFormat: .rgba16Float))
        let precise = NodeSpec(texture: TextureSpec(size: Self.size, pixelFormat: .rgba32Float))
        let first = StubNode("first", at: .main) { _, _ in precise }
        let second = StubNode("second", at: .main) { input, _ in
            guard input == precise else { throw StubNode.Failure() }
            return doubled
        }
        var builder = Self.builder([first, second])
        builder.append(Self.yuv)
        #expect(builder.hook(.main)?.id == "second")
        #expect(builder.entries.map(Self.label) == ["rgb", "main", "first", "second"])
        #expect(builder.spec == doubled)
        guard case .step(let step) = builder.entries[2] else {
            Issue.record("Expected the first node's step")
            return
        }
        #expect(step.format == .rgba32Float)
        #expect(step.isolated)
    }

    @Test("Without nodes a hook adds its marker only", arguments: [nil, [any RenderNode]()])
    func hookWithoutNodesMarksOnly(_ nodes: [any RenderNode]?) {
        var builder = Self.builder(nodes)
        builder.append(Self.yuv)
        #expect(builder.hook(.main) == nil)
        #expect(builder.hook(.scale) == nil)
        #expect(builder.entries == [.step(Self.yuv), .hook(.main), .hook(.scale)])
        #expect(builder.spec == Self.input)
        #expect(builder.scaleSampler == nil)
    }

    @Test("A sampler at scale adds no step: the scale step runs it")
    func samplerAtScaleIsTheScaleFilter() {
        var builder = Self.builder([StubNode.sampler()])
        builder.append(Self.yuv)
        builder.hook(.main)
        #expect(builder.hook(.scale)?.id == "sampler")
        #expect(builder.entries.map(Self.label) == ["rgb", "main", "scale"])
        #expect(builder.scaleSampler == .init(index: 0, id: "sampler", isSampler: true))
    }

    @Test("`lastStep` sees past the markers")
    func lastStepSkipsMarkers() {
        var builder = Self.builder(nil)
        builder.hook(.main)
        #expect(builder.lastStep == nil)
        builder.append(Self.yuv)
        builder.hook(.scale)
        builder.hook(.scaled)
        #expect(builder.lastStep == Self.yuv)
    }

    /// A marker by its hook, a step by its node id or `rgb`.
    static func label(_ entry: StepEntry) -> String {
        switch entry {
        case .hook(let hook): hook.description
        case .step(let step):
            if case .node(let node) = step.operation { node.id } else { "rgb" }
        }
    }
}
