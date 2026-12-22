@testable import FlowMetal
@testable import FlowUserShaders
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import FlowShaderABI
import Metal
import Testing

/// Hand-written shaders compiled and run as nodes in both languages (docs/architecture/modules.md#usershaders).
@Suite("User shader nodes", .requiresMetal4)
struct UserShaderNodeTests {
    let runner: ShaderRunner

    init() throws {
        runner = try ShaderRunner()
    }

    /// Halves red: the same body in GLSL and in MSL, where the preamble gives `.metal` the same names.
    static func halving(_ stage: String, _ language: UserShaderLanguage) -> String {
        let flow = language == .metal ? "//!FLOW \(Metal4ShaderABI.major)\n" : ""
        return flow + """
        //!HOOK \(stage)
        //!BIND HOOKED
        vec4 hook() {
            return HOOKED_tex(HOOKED_pos) * vec4(0.5, 1.0, 1.0, 1.0);
        }
        """
    }

    static let stages: [(String, Hook)] = [
        ("LUMA", .plane(.luma)), ("CHROMA", .plane(.chroma)), ("CHROMA_SCALED", .planeScaled(.chroma)), ("NATIVE", .native),
        ("MAIN", .main), ("MAINPRESUB", .main), ("LINEAR", .linear), ("SIGMOID", .sigmoid), ("PREKERNEL", .preKernel),
        ("POSTKERNEL", .postKernel), ("SCALED", .scaled), ("OUTPUT", .output),
    ]

    @Test("A pass runs at each hook it names, in either language", arguments: stages, UserShaderLanguage.allCases)
    func runsAtEveryHook(stage: (String, Hook), language: UserShaderLanguage) async throws {
        let node = try await #require(runner.nodes(Self.halving(stage.0, language), language).first)
        #expect(node.descriptor.placement == .display(stage.1))
        #expect(node.descriptor.bindings.isEmpty, "HOOKED is the input")
        let color = SIMD4<Float>(0.8, 0.4, 0.2, 1)
        let input = try runner.texture(width: 8, height: 6) { _, _ in color }
        let image = try runner.run(node, input: input)
        #expect(image.width == 8 && image.height == 6)
        #expect(image.pixels.allSatisfy { isClose($0, SIMD4(0.4, 0.4, 0.2, 1)) })
    }

    @Test("A stage Flow has no hook for makes no node")
    func unknownStageMakesNoNode() async throws {
        #expect(try await runner.nodes(Self.halving("DEBAND", .glsl)).isEmpty)
    }

    @Test("Each pass at each of its hooks is a node of its own, in file order; SAVE and BIND name the namespace")
    func passesAndHooks() async throws {
        let nodes = try await runner.nodes("""
        //!HOOK LUMA
        //!HOOK CHROMA
        //!BIND HOOKED
        //!SAVE EDGES
        vec4 hook() { return HOOKED_tex(HOOKED_pos); }

        //!HOOK MAIN
        //!BIND HOOKED
        //!BIND EDGES
        //!BIND MAINPRESUB
        //!SAVE MAIN
        vec4 hook() { return HOOKED_tex(HOOKED_pos) + EDGES_tex(EDGES_pos); }
        """)
        #expect(nodes.map(\.descriptor.id) == ["test.glsl#0@LUMA", "test.glsl#0@CHROMA", "test.glsl#1@MAIN"])
        #expect(nodes.map(\.descriptor.placement) == [.display(.plane(.luma)), .display(.plane(.chroma)), .display(.main)])
        #expect(nodes[0].descriptor.savedTexture == DisplayTextureName("EDGES"))
        // MAINPRESUB is MAIN, the hooked stage: the input; saving the hooked stage replaces it.
        #expect(nodes[2].descriptor.bindings == [DisplayTextureName("EDGES")])
        #expect(nodes[2].descriptor.savedTexture == nil)
    }

    @Test("A bound texture reads with its multiplier and size", arguments: UserShaderLanguage.allCases)
    func bindsATexture(language: UserShaderLanguage) async throws {
        let flow = language == .metal ? "//!FLOW \(Metal4ShaderABI.major)\n" : ""
        let node = try await #require(runner.nodes(flow + """
        //!HOOK MAIN
        //!BIND LUMA
        vec4 hook() {
            return vec4(LUMA_tex(LUMA_pos).x, LUMA_size.x, LUMA_mul, 1.0);
        }
        """, language).first)
        #expect(node.descriptor.bindings == [.luma])
        #expect(!node.descriptor.readsInput)
        let image = try runner.run(node, input: runner.texture(width: 4, height: 4))
        #expect(image.pixels.allSatisfy { isClose($0, SIMD4(Float(ShaderRunner.lumaCode) / 255, 4, 1, 1)) })
    }

    @Test("A pass reads its input only if it binds HOOKED or the hooked stage; reading its size does not")
    func readsInputOnlyIfBound() async throws {
        let nodes = try await runner.nodes("""
        //!HOOK MAIN
        //!BIND HOOKED
        //!SAVE A
        vec4 hook() { return HOOKED_tex(HOOKED_pos); }

        //!HOOK MAIN
        //!BIND MAINPRESUB
        //!SAVE B
        vec4 hook() { return MAINPRESUB_tex(MAINPRESUB_pos); }

        //!HOOK MAIN
        //!BIND A
        //!BIND B
        //!WIDTH HOOKED.w
        //!HEIGHT HOOKED.h
        vec4 hook() { return A_tex(A_pos) + B_tex(B_pos); }
        """)
        #expect(nodes.map(\.descriptor.readsInput) == [true, true, false])
    }

    @Test("TEXTUREs sample with their FILTER and BORDER, 16f from 32-bit floats, 3 components with alpha one", arguments: UserShaderLanguage.allCases)
    func constantTextures(language: UserShaderLanguage) async throws {
        let flow = language == .metal ? "//!FLOW \(Metal4ShaderABI.major)\n" : ""
        let node = try await #require(runner.nodes(flow + """
        //!TEXTURE RAMP
        //!SIZE 2
        //!FORMAT r8
        //!FILTER LINEAR
        00ff

        //!TEXTURE TILE
        //!SIZE 2 1
        //!FORMAT r16f
        //!BORDER REPEAT
        0000803f0000003f

        //!TEXTURE COLOR
        //!SIZE 1 1 1
        //!FORMAT rgb8
        204080

        //!HOOK MAIN
        //!BIND HOOKED
        //!BIND RAMP
        //!BIND TILE
        //!BIND COLOR
        vec4 hook() {
            return vec4(RAMP_tex(0.5).x, TILE_tex(vec2(1.25, 0.5)).x, TILE_tex(vec2(-0.25, 0.5)).x, COLOR_tex(vec3(0.5)).a);
        }
        """, language).first)
        #expect(node.descriptor.bindings.isEmpty, "TEXTUREs are the shader's own")
        #expect(node.residencySet != nil)
        let image = try runner.run(node, input: runner.texture(width: 2, height: 2))
        // LINEAR halfway; NEAREST and REPEAT: 1.25 is the first texel, -0.25 the second.
        #expect(image.pixels.allSatisfy { isClose($0, SIMD4(0.5, 1, 0.5, 1), tolerance: 2e-3) }, "\(image.pixels)")
    }

    @Test("WIDTH and HEIGHT size the output; WHEN 0 leaves the node out; OUTPUT is the video in the output")
    func expressions() async throws {
        let node = try await #require(runner.nodes("""
        //!PARAM scale
        //!TYPE int
        //!MINIMUM 0
        2
        //!HOOK LUMA
        //!BIND HOOKED
        //!WHEN OUTPUT.w HOOKED.w / 1.3 > scale *
        //!WIDTH HOOKED.w scale *
        //!HEIGHT HOOKED.h 2 *
        vec4 hook() { return HOOKED_tex(HOOKED_pos); }
        """).first)
        let input = NodeSpec(texture: TextureSpec(size: PixelSize(width: 100, height: 50), pixelFormat: .rgba16Float))
        let upscaling = NodeContext(hook: .plane(.luma), nativeSize: PixelSize(width: 100, height: 50), scaledSize: PixelSize(width: 200, height: 100))
        #expect(try node.configure(input: input, context: upscaling).output.texture.size == PixelSize(width: 200, height: 100))
        let tripled = NodeContext(
            hook: .plane(.luma),
            nativeSize: PixelSize(width: 100, height: 50),
            scaledSize: PixelSize(width: 200, height: 100),
            arguments: ["scale": .int(3)]
        )
        #expect(try node.configure(input: input, context: tripled).output.texture.size == PixelSize(width: 300, height: 100))
        let same = NodeContext(hook: .plane(.luma), nativeSize: PixelSize(width: 100, height: 50), scaledSize: PixelSize(width: 100, height: 50))
        #expect(throws: UserShaderNode.Skip.self) { try node.configure(input: input, context: same) }
        let off = NodeContext(
            hook: .plane(.luma),
            nativeSize: PixelSize(width: 100, height: 50),
            scaledSize: PixelSize(width: 200, height: 100),
            arguments: ["scale": .int(0)]
        )
        #expect(throws: UserShaderNode.Skip.self) { try node.configure(input: input, context: off) }
    }

    /// Variable and DYNAMIC parameters are uniforms: a new value reaches the next frame without recompiling.
    @Test("Uniform parameters follow the instance's arguments at configure", arguments: UserShaderLanguage.allCases)
    func uniformParameters(language: UserShaderLanguage) async throws {
        let flow = language == .metal ? "//!FLOW \(Metal4ShaderABI.major)\n" : ""
        let node = try await #require(runner.nodes(flow + """
        //!PARAM gain
        //!TYPE DYNAMIC float
        //!MAXIMUM 4.0
        1.0
        //!PARAM offset
        //!TYPE int
        3
        //!PARAM mode
        //!TYPE ENUM int
        dark
        bright
        //!HOOK MAIN
        //!BIND HOOKED
        vec4 hook() {
            return vec4(HOOKED_tex(HOOKED_pos).x * gain, float(offset), float(mode == bright), 1.0);
        }
        """, language).first)
        let input = try runner.texture(width: 2, height: 2) { _, _ in SIMD4(0.25, 0, 0, 1) }
        let defaults = try runner.run(node, input: input)
        #expect(defaults.pixels.allSatisfy { isClose($0, SIMD4(0.25, 3, 0, 1)) })
        let context = NodeContext(hook: .main, nativeSize: PixelSize(width: 2, height: 2), scaledSize: PixelSize(width: 2, height: 2), arguments: [
            "gain": .double(9), "offset": .int(-2), "mode": .string("bright"),
        ])
        let set = try runner.run(node, input: input, context: context)
        // gain clamps to its maximum.
        #expect(set.pixels.allSatisfy { isClose($0, SIMD4(1, -2, 1, 1)) })

        // Each plan's state keeps its values: a pipeline of the plan before keeps drawing with them.
        let spec = NodeSpec(texture: TextureSpec(size: PixelSize(width: 2, height: 2), pixelFormat: .rgba16Float))
        let unset = NodeContext(hook: .main, nativeSize: PixelSize(width: 2, height: 2), scaledSize: PixelSize(width: 2, height: 2))
        let before = try #require(node.configure(input: spec, context: unset).state as? UserShaderNode.State)
        let after = try #require(node.configure(input: spec, context: context).state as? UserShaderNode.State)
        #expect(before.parameterBits != after.parameterBits)
        #expect(try (node.configure(input: spec, context: unset).state as? UserShaderNode.State)?.parameterBits == before.parameterBits)
    }

    @Test("CONSTANT and DEFINE parameters are compiled in", arguments: UserShaderLanguage.allCases)
    func compiledParameters(language: UserShaderLanguage) async throws {
        let flow = language == .metal ? "//!FLOW \(Metal4ShaderABI.major)\n" : ""
        let text = flow + """
        //!PARAM taps
        //!TYPE DEFINE
        2
        //!PARAM weight
        //!TYPE CONSTANT float
        0.5
        //!HOOK MAIN
        //!BIND HOOKED
        vec4 hook() {
        #if taps == 4
            return vec4(4.0, weight, 0.0, 1.0);
        #else
            return vec4(2.0, weight, 0.0, 1.0);
        #endif
        }
        """
        let input = try runner.texture(width: 2, height: 2)
        let defaults = try await runner.run(#require(runner.nodes(text, language).first), input: input)
        #expect(defaults.pixels.allSatisfy { isClose($0, SIMD4(2, 0.5, 0, 1)) })
        let set = try await runner.run(#require(runner.nodes(text, language, arguments: ["taps": .int(4), "weight": .double(0.25)]).first), input: input)
        #expect(set.pixels.allSatisfy { isClose($0, SIMD4(4, 0.25, 0, 1)) })
    }

    @Test("COMPUTE passes write their blocks with imageStore", arguments: UserShaderLanguage.allCases)
    func computePass(language: UserShaderLanguage) async throws {
        let source = switch language {
        case .glsl: """
            //!HOOK MAIN
            //!BIND HOOKED
            //!COMPUTE 16 8 8 8
            void hook() {
                for (int row = 0; row < 1; row++) {
                    ivec2 base = ivec2(gl_WorkGroupID) * ivec2(16, 8) + ivec2(gl_LocalInvocationID);
                    imageStore(out_image, base, HOOKED_tex(HOOKED_map(base)) + vec4(0.0, 0.5, 0.0, 0.0));
                    ivec2 right = base + ivec2(8, 0);
                    imageStore(out_image, right, HOOKED_tex(HOOKED_map(right)) + vec4(0.0, 0.5, 0.0, 0.0));
                }
            }
            """
        case .metal: """
            //!FLOW \(Metal4ShaderABI.major)
            //!HOOK MAIN
            //!BIND HOOKED
            //!COMPUTE 16 8 8 8
            void hook() {
                const int2 base = int2(threadgroup_position_in_grid) * int2(16, 8) + int2(thread_position_in_threadgroup);
                for (int column = 0; column < 2; column++) {
                    const int2 at = base + int2(8 * column, 0);
                    out_image.write(HOOKED_tex(HOOKED_map(at)) + vec4(0.0, 0.5, 0.0, 0.0), uint2(at));
                }
            }
            """
        }
        let node = try await #require(runner.nodes(source, language).first)
        let input = try runner.texture(width: 32, height: 16) { x, y in SIMD4(Float(x) / 32, 0, Float(y) / 16, 1) }
        let image = try runner.run(node, input: input)
        for y in 0..<16 {
            for x in 0..<32 {
                #expect(isClose(image[x, y], SIMD4(Float(x) / 32, 0.5, Float(y) / 16, 1)), "(\(x), \(y))")
            }
        }
    }

    @Test("frame, random, input_size, and target_size come from the frame's FlowFrameInfo", arguments: UserShaderLanguage.allCases)
    func frameConstants(language: UserShaderLanguage) async throws {
        let flow = language == .metal ? "//!FLOW \(Metal4ShaderABI.major)\n" : ""
        let node = try await #require(runner.nodes(flow + """
        //!HOOK MAIN
        vec4 hook() {
            return vec4(float(frame), random, input_size.x, target_size.y);
        }
        """, language).first)
        let info = FlowFrameInfo(size: SIMD4(1920, 1080, 1280, 720), textureOffset: .zero, frame: 7, random: 0.25, transfer: FLOW_TRANSFER_SDR)
        let image = try runner.run(node, input: runner.texture(width: 2, height: 2), frameInfo: info)
        #expect(image.pixels.allSatisfy { isClose($0, SIMD4(7, 0.25, 1920, 720)) })
    }

    @Test("linearize undoes the source's transfer function at every hook, as libplacebo's", arguments: UserShaderLanguage.allCases)
    func linearize(language: UserShaderLanguage) async throws {
        let flow = language == .metal ? "//!FLOW \(Metal4ShaderABI.major)\n" : ""
        let body = """
        //!BIND HOOKED
        vec4 hook() {
            vec4 color = HOOKED_tex(HOOKED_pos);
            return vec4(linearize(color).x, delinearize(linearize(color)).x, 0.0, 1.0);
        }
        """
        let input = try runner.texture(width: 2, height: 2) { _, _ in SIMD4(0.5, 0.5, 0.5, 1) }
        let main = try await runner.run(#require(runner.nodes(flow + "//!HOOK MAIN\n" + body, language).first), input: input)
        #expect(main.pixels.allSatisfy { isClose($0, SIMD4(pow(0.5, 2.4), 0.5, 0, 1)) })
        // In linear light too: libplacebo's linearize reads the source's color space, not the hook's.
        let linear = try await runner.run(#require(runner.nodes(flow + "//!HOOK LINEAR\n" + body, language).first), input: input)
        #expect(linear.pixels.allSatisfy { isClose($0, SIMD4(pow(0.5, 2.4), 0.5, 0, 1)) })
        // PQ: the 203 cd/m² code value is 1.
        let pqWhite: Float = 0.58069
        let pq = FlowFrameInfo(size: .zero, textureOffset: .zero, frame: 0, random: 0, transfer: FLOW_TRANSFER_PQ)
        let white = try runner.texture(width: 2, height: 2) { _, _ in SIMD4(pqWhite, pqWhite, pqWhite, 1) }
        let hdr = try await runner.run(#require(runner.nodes(flow + "//!HOOK MAIN\n" + body, language).first), input: white, frameInfo: pq)
        #expect(hdr.pixels.allSatisfy { isClose($0, SIMD4(1, pqWhite, 0, 1), tolerance: 2e-3) })
    }
}
