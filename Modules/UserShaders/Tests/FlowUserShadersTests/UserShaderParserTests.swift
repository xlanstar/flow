import FlowUserShaders
import Testing

/// `UserShader(parsing:language:)` on the structure of common mpv shaders (`ShaderCorpus`).
@Suite("User shader parsing")
struct UserShaderParserTests {
    /// Sizes for `HOOKED`, the hooked stage, other textures, and `OUTPUT`, as a 1080p source shown at 4K.
    static func resolve(_ reference: UserShaderExpression.Reference) -> Double? {
        let sizes: [String: (Double, Double)] = [
            "HOOKED": (1920, 1080), "LUMA": (1920, 1080), "CHROMA": (960, 540), "MAIN": (1920, 1080),
            "MODEL1": (1920, 1080), "conv2d_tf": (1920, 1080), "PREKERNEL": (1920, 1080), "POSTKERNEL": (3840, 2160),
            "NATIVE_CROPPED": (1920, 1080), "OUTPUT": (3840, 2160),
        ]
        return switch reference {
        case .width(let name): sizes[name]?.0
        case .height(let name): sizes[name]?.1
        case .variable: nil
        }
    }

    /// The 1-based line of `text`'s first occurrence in `source`.
    static func line(of text: String, in source: String) throws -> Int {
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false)
        return try #require(lines.firstIndex { $0.contains(text) }) + 1
    }

    @Test("FSRCNNX: passes chained through SAVE, doubled by the last")
    func fsrcnnx() throws {
        let shader = try UserShader(parsing: ShaderCorpus.fsrcnnx, language: .glsl)
        #expect(shader.passes.map(\.title) == ["feature map 1", "mapping 1", "aggregation"])
        #expect(shader.passes.allSatisfy { $0.hooks == ["LUMA"] })
        #expect(shader.passes.map(\.bindings) == [["LUMA"], ["FEATURE1"], ["MODEL1"]])
        #expect(shader.passes.map(\.savedTexture) == ["FEATURE1", "MODEL1", nil])
        #expect(shader.passes.map(\.components) == [4, 4, 1])
        for pass in shader.passes {
            #expect(try pass.isEnabled(Self.resolve))
            #expect(try !pass.isEnabled { $0 == .width("OUTPUT") || $0 == .height("OUTPUT") ? 1920 : Self.resolve($0) })
        }
        let first = shader.passes[0]
        #expect(try first.outputSize(Self.resolve) == (1920, 1080))
        let last = shader.passes[2]
        #expect(try last.outputSize(Self.resolve) == (3840, 2160))
        #expect(last.references == [.width("MODEL1"), .height("MODEL1"), .width("OUTPUT"), .height("OUTPUT"), .width("LUMA"), .height("LUMA")])
    }

    @Test("Bodies keep their text and first line")
    func bodies() throws {
        let shader = try UserShader(parsing: ShaderCorpus.fsrcnnx, language: .glsl)
        let first = shader.passes[0]
        #expect(try first.bodyLine == (Self.line(of: "vec4 res = vec4(0.1", in: ShaderCorpus.fsrcnnx)) - 1)
        #expect(first.body.hasPrefix("vec4 hook() {\n    vec4 res"))
        #expect(first.body.hasSuffix("    return res;\n}\n"))
        #expect(!shader.passes.contains { $0.body.contains("//!") })
    }

    @Test("RAVU: a lookup texture and compute passes")
    func ravu() throws {
        let shader = try UserShader(parsing: ShaderCorpus.ravu, language: .glsl)
        let texture = try #require(shader.textures.first)
        #expect(texture.name == "ravu_lut3")
        #expect(texture.size == [2, 2])
        #expect(texture.format == UserShaderTextureFormat(components: 4, bitsPerComponent: 16, kind: .float))
        #expect(texture.filter == .nearest && texture.border == .clamp && !texture.isStorage)
        #expect(texture.data.count == 32)
        #expect(texture.data.prefix(4) == [0x00, 0x3C, 0x00, 0x38])

        #expect(shader.passes.count == 2)
        #expect(shader.bindings(of: shader.passes[0]) == [.hooked, .userTexture("ravu_lut3")])
        #expect(shader.passes[0].compute == UserShaderPass.ComputeSize(blockWidth: 32, blockHeight: 8, threadsWidth: 32, threadsHeight: 8))
        #expect(shader.passes[1].compute == UserShaderPass.ComputeSize(blockWidth: 64, blockHeight: 16, threadsWidth: 32, threadsHeight: 8))
        #expect(shader.passes[1].offset == .fixed(x: -0.5, y: -0.5))
        #expect(try shader.passes[1].outputSize(Self.resolve) == (3840, 2160))
        #expect(try shader.passes.allSatisfy { try $0.isEnabled(Self.resolve) })
    }

    @Test("Anime4K: MAIN passes that save over MAIN")
    func anime4K() throws {
        let shader = try UserShader(parsing: ShaderCorpus.anime4K, language: .glsl)
        #expect(shader.passes.map(\.hooks) == [["MAIN"], ["MAIN"]])
        #expect(shader.passes[1].savedTexture == "MAIN")
        #expect(shader.bindings(of: shader.passes[1]) == [.texture("MAIN"), .texture("conv2d_tf")])
        #expect(shader.passes[0].body.hasPrefix("#define go_0(x_off, y_off)"))
        #expect(try shader.passes[1].outputSize(Self.resolve) == (3840, 2160))
        #expect(try shader.passes[0].isEnabled(Self.resolve))
    }

    @Test("ArtCNN: .width and .height spell out the size")
    func artCNN() throws {
        let shader = try UserShader(parsing: ShaderCorpus.artCNN, language: .glsl)
        #expect(shader.passes[1].width == UserShaderExpression(terms: [.reference(.width("LUMA")), .constant(2), .binary(.multiply)]))
        #expect(try shader.passes[1].outputSize(Self.resolve) == (3840, 2160))
    }

    @Test("KrigBilateral: chroma passes, the last aligned to luma")
    func krigBilateral() throws {
        let shader = try UserShader(parsing: ShaderCorpus.krigBilateral, language: .glsl)
        #expect(shader.passes.map(\.hooks) == [["CHROMA"], ["CHROMA"]])
        // WIDTH alone: the height stays the hooked texture's.
        #expect(try shader.passes[0].outputSize(Self.resolve) == (1920, 1080))
        #expect(shader.passes[1].offset == .align)
        #expect(shader.passes[1].title == "KrigBilateral Upscaling UV")
        #expect(try shader.passes[1].isEnabled(Self.resolve))
        #expect(try !shader.passes[1].isEnabled { $0 == .width("CHROMA") ? 1920 : Self.resolve($0) })
    }

    @Test("SSimSuperRes: POSTKERNEL passes reading PREKERNEL")
    func ssimSuperRes() throws {
        let shader = try UserShader(parsing: ShaderCorpus.ssimSuperRes, language: .glsl)
        #expect(shader.passes.map(\.hooks) == [["POSTKERNEL"], ["POSTKERNEL"]])
        #expect(shader.bindings(of: shader.passes[1]) == [.hooked, .texture("PREKERNEL"), .texture("LOWRES")])
        #expect(try shader.passes[0].outputSize(Self.resolve) == (1920, 1080))
        #expect(shader.passes[0].references.contains(.height("NATIVE_CROPPED")))
        #expect(try shader.passes[1].isEnabled(Self.resolve))
    }

    @Test("A buffer with variables, storage, and no data")
    func buffer() throws {
        let shader = try UserShader(parsing: ShaderCorpus.parameters, language: .glsl)
        let buffer = try #require(shader.buffers.first)
        #expect(buffer.name == "weights")
        #expect(buffer.isStorage)
        #expect(buffer.variables == [
            UserShaderBuffer.Variable(type: UserShaderVariableType(scalar: .float), name: "scale"),
            UserShaderBuffer.Variable(type: UserShaderVariableType(scalar: .float, rows: 4), name: "kernel", arrayCount: 2),
        ])
        #expect(buffer.data.isEmpty)
        #expect(shader.bindings(of: shader.passes[0]) == [.hooked, .buffer("weights")])
    }

    @Test("A pass hooks several stages and defaults to HOOKED's size")
    func defaults() throws {
        let shader = try UserShader(parsing: "//!HOOK LUMA\n//!HOOK CHROMA\n//!HOOK RGB\nvec4 hook() { return vec4(0.0); }\n", language: .glsl)
        let pass = try #require(shader.passes.first)
        #expect(pass.hooks == ["LUMA", "CHROMA", "RGB"])
        #expect(pass.bodyLine == 4)
        #expect(pass.references == [.width("HOOKED"), .height("HOOKED")])
        #expect(pass.offset == .fixed(x: 0, y: 0))
        #expect(pass.components == nil && pass.compute == nil && pass.savedTexture == nil && pass.title == nil)
        #expect(try pass.isEnabled { _ in nil })
        #expect(try pass.outputSize { $0 == .width("HOOKED") ? 1279.6 : 720.4 } == (1280, 720))
    }

    @Test("CRLF line endings and indented directives")
    func lineEndings() throws {
        let source = "// header\r\n  //!HOOK MAIN  \r\n\t//!BIND HOOKED\r\nvec4 hook() {\r\n  return HOOKED_tex(HOOKED_pos);\r\n}\r\n"
        let pass = try #require(UserShader(parsing: source, language: .glsl).passes.first)
        #expect(pass.hooks == ["MAIN"])
        #expect(pass.bindings == ["HOOKED"])
        #expect(pass.bodyLine == 4)
        #expect(pass.body == "vec4 hook() {\n  return HOOKED_tex(HOOKED_pos);\n}\n")
    }

    @Test("Texture sizes, formats, and storage")
    func textures() throws {
        let source = """
        //!TEXTURE noise
        //!SIZE 4
        //!FORMAT r8
        //!FILTER LINEAR
        //!BORDER REPEAT
        00 7f 80 FF

        //!TEXTURE volume
        //!SIZE 1 2 2
        //!FORMAT rg16hf
        //!BORDER MIRROR
        0000003c 00380000
        003c003c 00000000

        //!TEXTURE scratch
        //!SIZE 64 64
        //!FORMAT r32f
        //!STORAGE

        //!HOOK MAIN
        //!BIND scratch
        void hook() {}
        """
        let shader = try UserShader(parsing: source, language: .glsl)
        #expect(shader.textures.map(\.name) == ["noise", "volume", "scratch"])
        #expect(shader.textures[0].size == [4])
        #expect(shader.textures[0].data == [0x00, 0x7F, 0x80, 0xFF])
        #expect(shader.textures[0].filter == .linear && shader.textures[0].border == .repeat)
        #expect(shader.textures[1].size == [1, 2, 2])
        #expect(shader.textures[1].border == .mirror)
        #expect(shader.textures[1].data.count == 16)
        #expect(shader.textures[2].isStorage && shader.textures[2].data.isEmpty)
    }

    @Test(
        "Format names",
        arguments: [
            ("r8", UserShaderTextureFormat(components: 1, bitsPerComponent: 8, kind: .unorm)),
            ("rg16", UserShaderTextureFormat(components: 2, bitsPerComponent: 16, kind: .unorm)),
            ("rgba8s", UserShaderTextureFormat(components: 4, bitsPerComponent: 8, kind: .snorm)),
            ("rgb32u", UserShaderTextureFormat(components: 3, bitsPerComponent: 32, kind: .uint)),
            ("r16i", UserShaderTextureFormat(components: 1, bitsPerComponent: 16, kind: .sint)),
            ("rgba16hf", UserShaderTextureFormat(components: 4, bitsPerComponent: 16, kind: .float)),
            // libplacebo fills `16f` from 32-bit floats.
            ("rgba16f", UserShaderTextureFormat(components: 4, bitsPerComponent: 16, kind: .float, dataBitsPerComponent: 32)),
            ("r32f", UserShaderTextureFormat(components: 1, bitsPerComponent: 32, kind: .float)),
        ]
    )
    func formats(name: String, format: UserShaderTextureFormat) {
        #expect(UserShaderTextureFormat(name: name) == format)
    }

    @Test("A 16f texel takes 32-bit floats in the file, as libplacebo's")
    func halfFloatData() throws {
        #expect(UserShaderTextureFormat(name: "rgba16f")?.bytesPerTexel == 16)
        #expect(UserShaderTextureFormat(name: "rgba16hf")?.bytesPerTexel == 8)
        let shader = try UserShader(parsing: "//!TEXTURE lut\n//!SIZE 1\n//!FORMAT r16f\n0000803f\n", language: .glsl)
        #expect(shader.textures.first?.data.count == 4)
    }

    @Test("Unknown format names", arguments: ["", "bgra8", "rgba", "r12", "r32", "r8f", "r32hf", "rgbaa8", "rgba8x"])
    func unknownFormats(name: String) {
        #expect(UserShaderTextureFormat(name: name) == nil)
    }

    @Test("GLSL variable types round-trip their names", arguments: ["float", "vec3", "ivec2", "uint", "uvec4", "mat2", "mat3x4", "mat4x2"])
    func variableTypes(name: String) throws {
        #expect(try #require(UserShaderVariableType(glslName: name)).glslName == name)
    }

    @Test("Not GLSL variable types", arguments: ["double", "vec1", "vec5", "imat2", "mat1", "mat2x5", "mat2x3x4", "bool"])
    func notVariableTypes(name: String) {
        #expect(UserShaderVariableType(glslName: name) == nil)
    }

    @Test("A .metal shader declares its Flow major version")
    func metal() throws {
        let shader = try UserShader(parsing: ShaderCorpus.metal, language: .metal)
        #expect(shader.flowMajorVersion == 1)
        #expect(shader.passes.map(\.hooks) == [["MAIN"]])
        #expect(shader.passes[0].bodyLine == 5)
        #expect(UserShaderLanguage(fileExtension: "METAL") == .metal)
    }

    @Test("Text between //!FLOW and the first block is ignored")
    func metalGap() throws {
        let shader = try UserShader(parsing: "//!FLOW 1\n\n// Helpers follow.\n//!HOOK MAIN\nfloat4 hook() { return 0; }\n", language: .metal)
        #expect(shader.flowMajorVersion == 1)
        #expect(shader.passes.map(\.hooks) == [["MAIN"]])
        #expect(shader.passes[0].bodyLine == 5)
        #expect(UserShaderLanguage(fileExtension: "hook") == nil)
    }
}
