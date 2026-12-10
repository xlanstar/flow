import FlowModuleSDK
import FlowModuleSDKTesting
import Metal
import Synchronization
import Testing

@MainActor
struct EncodeAllocationTests {
    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func countsTheAllocationsOfEncode() throws {
        let host = try TestHost(moduleID: "com.example.uniforms", entry: { FlowModuleSDK.entry(UniformsModule.self, host: $0, module: $1, error: $2) })
        try host.activate()
        let device = try #require(MTLCreateSystemDefaultDevice())
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 2, height: 2, mipmapped: false)
        let input = try Metal4NodeTexture(texture: #require(device.makeTexture(descriptor: descriptor)))
        let textures = NodeTextures(output: NodeSpec(size: PixelSize(width: 2, height: 2), pixelFormat: .rgba16Float))
        let uniforms = try #require(device.makeBuffer(length: 256, options: .storageModeShared))

        let counts = try host.displayNodes.map { try $0.encodeAllocations(input: input, textures: textures, uniforms: uniforms) }
        #expect(counts.first == 0)
        #expect(counts.last.map { $0 > 0 } == true)
        #expect(uniforms.contents().load(as: UInt32.self) == 1)
    }
}

/// Nodes whose `encode` calls no Metal, so the counts hold under Metal's debug layer, which scripts/test.sh turns on.
final class UniformsModule: FlowModule {
    static let uses: Set<Capability> = [.displayNode, .displayNodeMetal4]

    init(host: ModuleHost) {}

    func activate(_ components: ComponentRegistry) throws {
        try components.register(UniformsNode(allocates: false))
        try components.register(UniformsNode(allocates: true))
    }
}

/// Writes its uniforms; with `allocates`, keeps each frame's in a new array too.
final class UniformsNode: Metal4ShaderNode {
    let descriptor: NodeDescriptor
    let allocates: Bool
    private let frames = Mutex<[[UInt32]]>([])

    init(allocates: Bool) {
        descriptor = NodeDescriptor(id: allocates ? "com.example.uniforms.allocating" : "com.example.uniforms.quiet", hook: .main, isPointwise: true)
        self.allocates = allocates
    }

    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        NodeTextures(output: input)
    }

    func prepare(device: any MTLDevice) throws {}

    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) {
        pass.uniforms.storeBytes(of: 1, as: UInt32.self)
        if allocates { frames.withLock { $0.append([1]) } }
    }
}
