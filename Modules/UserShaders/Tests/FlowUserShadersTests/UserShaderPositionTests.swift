@testable import FlowUserShaders
import FlowMedia
import FlowMetal
import FlowModuleAPI
import Testing

/// Where passes place their output and sample their textures, as libplacebo does
/// (docs/architecture/modules.md#usershaders).
@Suite("User shader positions", .requiresMetal4)
struct UserShaderPositionTests {
    let runner: ShaderRunner

    init() throws {
        runner = try ShaderRunner()
    }

    @Test("OFFSET moves the output, ALIGN and a texture saved under another name sit where the source does")
    func offsets() async throws {
        let nodes = try await runner.nodes("""
        //!HOOK CHROMA
        //!BIND HOOKED
        //!OFFSET 0.5 -1.0
        vec4 hook() { return HOOKED_tex(HOOKED_pos); }

        //!HOOK CHROMA
        //!BIND HOOKED
        //!WIDTH HOOKED.w 2 *
        //!OFFSET ALIGN
        vec4 hook() { return HOOKED_tex(HOOKED_pos); }

        //!HOOK CHROMA
        //!BIND HOOKED
        //!SAVE LOWRES
        vec4 hook() { return HOOKED_tex(HOOKED_pos); }

        //!HOOK CHROMA
        //!BIND HOOKED
        vec4 hook() { return HOOKED_tex(HOOKED_pos); }
        """)
        // Chroma sited left of 4:2:0: a quarter chroma texel off.
        let input = NodeSpec(
            texture: TextureSpec(size: PixelSize(width: 4, height: 2), pixelFormat: .rgba16Float),
            transform: TextureTransform(offset: SIMD2(-0.0625, 0))
        )
        let context = NodeContext(hook: .plane(.chroma), nativeSize: PixelSize(width: 8, height: 4), scaledSize: PixelSize(width: 8, height: 4))
        let offsets = try nodes.map { try $0.configure(input: input, context: context).output.transform.offset }
        #expect(offsets == [SIMD2(-0.0625 - 0.125, 0.5), .zero, .zero, SIMD2(-0.0625, 0)])
    }

    @Test("Positions map whole pictures onto each other; with ALIGN they add where each texture's samples sit")
    func alignedPositions() async throws {
        let node = try await #require(runner.nodes("""
        //!HOOK MAIN
        //!BIND HOOKED
        //!OFFSET ALIGN
        vec4 hook() { return vec4(HOOKED_pos * HOOKED_size, 0.0, 1.0); }
        """).first)
        let input = try runner.texture(width: 4, height: 2)
        let moved = TextureTransform(offset: SIMD2(-0.125, 0))
        let image = try runner.run(node, input: input, inputTransform: moved)
        // A source position half a texel right of each output pixel's center.
        #expect(isClose(image[1, 0], SIMD4(2.0, 0.5, 0, 1)), "\(image[1, 0])")
    }

    @Test("Expressions read textures the pass does not bind, which the graph then gives; NATIVE_CROPPED is NATIVE")
    func unboundSize() async throws {
        let node = try await #require(runner.nodes("""
        //!HOOK MAIN
        //!BIND HOOKED
        //!WIDTH NATIVE_CROPPED.w
        //!WHEN LUMA.h HOOKED.h =
        vec4 hook() { return HOOKED_tex(HOOKED_pos); }
        """).first)
        #expect(node.descriptor.bindings == [.luma, .native])
        let input = NodeSpec(texture: TextureSpec(size: PixelSize(width: 8, height: 8), pixelFormat: .rgba16Float))
        let native = NodeSpec(texture: TextureSpec(size: PixelSize(width: 6, height: 8), pixelFormat: .rgba16Float))
        let context = NodeContext(
            hook: .main,
            nativeSize: PixelSize(width: 8, height: 8),
            scaledSize: PixelSize(width: 8, height: 8),
            bindings: [.luma: native, .native: native]
        )
        #expect(try node.configure(input: input, context: context).output.texture.size == PixelSize(width: 6, height: 8))
        // One the graph did not give leaves the node out, as libplacebo skips a pass reading a texture that is not there.
        #expect(throws: UserShaderNode.Skip.self) {
            try node.configure(
                input: input,
                context: NodeContext(hook: .main, nativeSize: PixelSize(width: 8, height: 8), scaledSize: PixelSize(width: 8, height: 8))
            )
        }
    }
}
