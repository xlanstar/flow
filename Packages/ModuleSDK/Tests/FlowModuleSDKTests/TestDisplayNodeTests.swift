import FlowModuleSDK
import FlowModuleSDKTesting
import Metal
import Synchronization
import Testing

/// What `TestDisplayNode` gives a node at its hook, and what it refuses (docs/module-sdk.md#testing).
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

    /// A decoded plane is integers, which the pass's multiplier scales to the normalized values: 1023 of 10 bits to 1.
    @Test(.enabled(if: TestDisplayNode.supportsMetal4), arguments: [8, 10, 12, 16]) func decodedPlanesHaveAMultiplier(bitDepth: Int) throws {
        let maximum = Float((1 << bitDepth) - 1)
        let level = (0.25 * maximum).rounded() / maximum
        let plane = TestImage(width: 2, height: 1, fill: SIMD4(repeating: level), storage: .decoded(bitDepth: bitDepth))
        let node = try #require(host.displayNode("statistics"))
        let sum = try node.render(plane, bindings: ["CHROMA": plane])
        #expect(sum.pixels.allSatisfy { abs($0.x - 2 * level) < 1e-6 && abs($0.y - level) < 1e-6 }, "\(sum)")
        _ = try node.gpuTimes(plane, bindings: ["CHROMA": plane], frames: 1)
        #expect(SumNode.reads.withLock(\.self) == [
            .init(spec: .r16Float, texture: bitDepth == 8 ? .r8Unorm : .r16Unorm, multiplier: bitDepth == 8 ? 1 : 65_535 / maximum),
            .init(spec: .rg16Float, texture: bitDepth == 8 ? .rg8Unorm : .rg16Unorm, multiplier: bitDepth == 8 ? 1 : 65_535 / maximum),
        ])
        #expect(throws: ModuleError(.failed, "only a plane is decoded, not a picture of 4 channels")) {
            try host.displayNode("main")?.render(plane, bindings: ["CHROMA": plane])
        }
    }

    /// As in Flow, a node reads and binds what another wrote in the format that one wrote.
    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func whatANodeWroteKeepsItsFormat() throws {
        let image = TestImage(width: 2, height: 1, fill: SIMD4(0.25, 0.5, 0.75, 1))
        let statistics = try #require(host.displayNode("statistics")).render(image, bindings: ["CHROMA": image])
        #expect(statistics.storage == .float(.rgba32Float))
        let luma = try #require(host.displayNode("luma")).render(image, bindings: ["CHROMA": image])
        let binding = try #require(host.displayNode("binding"))
        func reads(_ input: TestImage, _ saved: TestImage) throws -> [SumNode.Read] {
            _ = try binding.render(input, bindings: ["STATISTICS": saved])
            return SumNode.reads.withLock(\.self)
        }
        #expect(try reads(image, image) == [.init(spec: .r16Float, texture: .r16Float), .init(spec: .rgba16Float, texture: .rgba16Float)])
        #expect(try reads(luma, luma) == [.init(spec: .r16Float, texture: .r16Float), .init(spec: .r16Float, texture: .r16Float)])
        #expect(try reads(statistics, statistics) == [.init(spec: .rgba32Float, texture: .rgba32Float), .init(spec: .rgba32Float, texture: .rgba32Float)])
        #expect(throws: ModuleError(.failed, "the image is r16Float, which lacks channels of the picture at main")) {
            try host.displayNode("main")?.render(luma, bindings: ["CHROMA": image])
        }
    }

    /// The source and the video in the output have the image's size unless given.
    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func sizesDefaultToTheImages() throws {
        let node = try #require(host.displayNode("luma"))
        let image = TestImage(width: 2, height: 1)
        _ = try node.render(image, nativeSize: PixelSize(width: 1, height: 1), bindings: ["CHROMA": image])
        #expect(throws: ModuleError(.failed, "the source is larger")) {
            try node.render(image, nativeSize: PixelSize(width: 4, height: 2), bindings: ["CHROMA": image])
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
            try node.configure(input: input, context: NodeContext(hook: .main, nativeSize: input.size, scaledSize: input.size))
        }
    }
}

/// Adds the texture it binds to its input, and writes the input's format, or `rgba32Float` for a saved texture; leaves
/// itself out for a source larger than the video in the output.
private final class SumNode: Metal4ShaderNode {
    /// A texture a node reads: the format `configure` got, and what `encode` got.
    struct Read: Equatable {
        var spec: TextureFormat
        var texture: MTLPixelFormat
        var multiplier: Float = 1
    }

    /// Encodes of the node at `main`, which one test runs.
    static let mainEncodes = Atomic(0)
    /// The input and the binding of the last node that ran.
    static let reads = Mutex([Read]())

    let descriptor: NodeDescriptor
    private let kernel = Metal4ComputeKernel(function: "sum", textures: 3, buffers: 1)
    private let specs = Mutex([TextureFormat]())

    init(id: String, hook: Hook, binding: String = "CHROMA", savedTexture: String? = nil) {
        descriptor = NodeDescriptor(id: "com.example.planes.\(id)", hook: hook, bindings: [binding], savedTexture: savedTexture)
    }

    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        guard context.nativeSize.width <= context.scaledSize.width else { throw ModuleError(.failed, "the source is larger") }
        specs.withLock { $0 = ([input] + context.bindings.values).map(\.pixelFormat) }
        var output = input
        if descriptor.savedTexture != nil { output.pixelFormat = .rgba32Float }
        return NodeTextures(output: output)
    }

    func prepare(device: any MTLDevice) throws {
        try kernel.prepare(device: device, library: device.makeLibrary(source: """
        #include <metal_stdlib>
        using namespace metal;
        [[kernel]] void sum(texture2d<float> a [[texture(0)]], texture2d<float> b [[texture(1)]],
                            texture2d<float, access::write> output [[texture(2)]], constant float2 &multipliers [[buffer(0)]],
                            uint2 pixel [[thread_position_in_grid]]) {
            if (any(pixel >= uint2(output.get_width(), output.get_height()))) { return; }
            output.write(a.read(pixel) * multipliers.x + b.read(pixel) * multipliers.y, pixel);
        }
        """, options: nil))
    }

    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) {
        if descriptor.hook == .main { Self.mainEncodes.wrappingAdd(1, ordering: .relaxed) }
        let textures = [pass.input, pass.bindings[0]]
        Self.reads.withLock { reads in
            reads = zip(specs.withLock(\.self), textures).map { Read(spec: $0, texture: $1.texture.pixelFormat, multiplier: $1.multiplier) }
        }
        pass.storeUniform(SIMD2(textures[0].multiplier, textures[1].multiplier), at: 0)
        kernel.dispatch(encoder, size: pass.output) { table in
            table.setAddress(pass.uniformAddress, index: 0)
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
        try components.register(SumNode(id: "binding", hook: .plane(.luma), binding: "STATISTICS"))
    }
}
