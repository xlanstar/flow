import FlowModuleSDK
import FlowModuleSDKTesting
import Metal
import Synchronization
import Testing

/// What `TestDisplayNode` gives a node at its hook, and what it refuses (docs/module-sdk.md#測試).
@MainActor
struct TestDisplayNodeTests {
    let host: TestHost

    init() throws {
        host = try TestHost(PlaneModule.self, moduleID: "com.example.planes")
        try host.activate()
    }

    /// A plane has only its channels: the node reads 0 for the rest, and 1 for alpha, and one channel holds what it writes.
    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func planesHaveTheirChannels() throws {
        let picture = TestImage(width: 2, height: 1, fill: SIMD4(0.25, 0.5, 0.75, 1))
        let chroma = ["CHROMA": TestImage(width: 2, height: 1, fill: SIMD4(0.125, 0.25, 0.75, 1))]
        let luma = try #require(host.displayNode("luma")).render(picture, bindings: chroma)
        #expect(luma == TestImage(width: 2, height: 1, fill: SIMD4(0.375, 0, 0, 1)))
        let saved = try #require(host.displayNode("statistics")).render(picture, bindings: chroma)
        #expect(saved == TestImage(width: 2, height: 1, fill: SIMD4(0.375, 0.25, 0, 2)))
    }

    /// The source and the video in the output have the image's size unless given.
    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func sizesDefaultToTheImages() throws {
        let node = try #require(host.displayNode("luma"))
        let image = TestImage(width: 2, height: 1)
        _ = try node.render(image, sourceSize: PixelSize(width: 1, height: 1), bindings: ["CHROMA": image])
        #expect(throws: ModuleError(.failed, "the source is larger")) {
            try node.render(image, sourceSize: PixelSize(width: 4, height: 2), bindings: ["CHROMA": image])
        }
    }

    /// Every frame encodes the node, and runs it on the GPU.
    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func gpuTimesRunEveryFrame() throws {
        let node = try #require(host.displayNode("main"))
        let image = TestImage(width: 1024, height: 1024)
        let times = try node.gpuTimes(image, bindings: ["CHROMA": image], frames: 5)
        #expect(times.count == 5)
        #expect(times.allSatisfy { $0 > .zero && $0 < .seconds(1) }, "\(times)")
        #expect(SumNode.mainEncodes.load(ordering: .relaxed) == 5)
    }

    @Test func refusesAFormatWithoutThePicturesChannels() throws {
        let node = try #require(host.displayNode("main"))
        let input = NodeSpec(size: PixelSize(width: 2, height: 2), pixelFormat: .r16Float)
        #expect(throws: ModuleError(.failed, "writes r16Float, which lacks channels of the picture at main")) {
            try node.configure(input: input, context: NodeContext(hook: .main, sourceSize: input.size, scaledSize: input.size))
        }
    }
}

/// Adds the texture it binds to its input, and writes the input's format, or `rgba32Float` for a saved texture; leaves
/// itself out for a source larger than the video in the output.
private final class SumNode: Metal4ShaderNode {
    /// Encodes of the node at `main`, which one test runs.
    static let mainEncodes = Atomic(0)

    let descriptor: NodeDescriptor
    private let kernel = Metal4ComputeKernel(function: "sum", textures: 3)

    init(id: String, hook: Hook, savedTexture: String? = nil) {
        descriptor = NodeDescriptor(id: "com.example.planes.\(id)", hook: hook, bindings: ["CHROMA"], savedTexture: savedTexture)
    }

    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        guard context.sourceSize.width <= context.scaledSize.width else { throw ModuleError(.failed, "the source is larger") }
        var output = input
        if descriptor.savedTexture != nil { output.pixelFormat = .rgba32Float }
        return NodeTextures(output: output)
    }

    func prepare(device: any MTLDevice) throws {
        try kernel.prepare(device: device, library: device.makeLibrary(source: """
        #include <metal_stdlib>
        using namespace metal;
        [[kernel]] void sum(texture2d<float> a [[texture(0)]], texture2d<float> b [[texture(1)]],
                            texture2d<float, access::write> output [[texture(2)]], uint2 pixel [[thread_position_in_grid]]) {
            if (all(pixel < uint2(output.get_width(), output.get_height()))) { output.write(a.read(pixel) + b.read(pixel), pixel); }
        }
        """, options: nil))
    }

    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) {
        if descriptor.hook == .main { Self.mainEncodes.wrappingAdd(1, ordering: .relaxed) }
        kernel.dispatch(encoder, size: pass.output) { table in
            table.setTexture(pass.input.texture.gpuResourceID, index: 0)
            table.setTexture(pass.bindings[0].texture.gpuResourceID, index: 1)
            table.setTexture(pass.output.gpuResourceID, index: 2)
        }
    }
}

private final class PlaneModule: FlowModule {
    static let uses: Set<Capability> = [.displayNode, .displayNodeMetal4]

    init(host: ModuleHost) {}

    func activate(_ components: ComponentRegistry) throws {
        try components.register(SumNode(id: "luma", hook: .plane(.luma)))
        try components.register(SumNode(id: "statistics", hook: .plane(.luma), savedTexture: "STATISTICS"))
        try components.register(SumNode(id: "main", hook: .main))
    }
}
