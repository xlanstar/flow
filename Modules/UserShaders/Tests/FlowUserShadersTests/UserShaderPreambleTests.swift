import FlowUserShaders
import Testing

/// `UserShaderGLSL.preamble`: mpv's built-ins as `#define`s of the runtime's identifiers.
@Suite("User shader GLSL preamble")
struct UserShaderPreambleTests {
    static let globals = """
    #define frame flow_frame
    #define random flow_random
    #define input_size flow_input_size
    #define target_size flow_target_size
    #define tex_offset flow_tex_offset
    #define linearize flow_linearize
    #define delinearize flow_delinearize

    """

    static func helpers(_ name: String, _ binding: Int) -> String {
        """
        #define \(name)_raw flow_tex\(binding)
        #define \(name)_pos flow_pos\(binding)
        #define \(name)_map flow_map\(binding)
        #define \(name)_size flow_size\(binding)
        #define \(name)_pt flow_pt\(binding)
        #define \(name)_off flow_off\(binding)
        #define \(name)_mul flow_mul\(binding)
        #define \(name)_rot mat2(1.0, 0.0, 0.0, 1.0)
        #define \(name)_tex(pos) (\(name)_mul * vec4(textureLod(\(name)_raw, pos, 0.0)))
        #define \(name)_texOff(off) \(name)_tex(\(name)_pos + \(name)_pt * vec2(off))
        #define \(name)_gather(pos, c) (\(name)_mul * vec4(textureGather(\(name)_raw, pos, c)))

        """
    }

    @Test("HOOKED also defines the stage that fired")
    func hooked() throws {
        let shader = try UserShader(parsing: ShaderCorpus.krigBilateral, language: .glsl)
        let preamble = UserShaderGLSL.preamble(for: shader.passes[1], stage: "CHROMA", in: shader)
        #expect(preamble == Self.globals + Self.helpers("HOOKED", 0) + Self.helpers("CHROMA", 0) + Self.helpers("LUMA", 1)
            + Self.helpers("LOWRES_Y", 2))
    }

    @Test("MAIN and MAINPRESUB are one texture")
    func main() throws {
        let shader = try UserShader(parsing: "//!HOOK MAINPRESUB\n//!BIND HOOKED\n//!BIND MAIN\n", language: .glsl)
        let preamble = UserShaderGLSL.preamble(for: shader.passes[0], stage: "MAINPRESUB", in: shader)
        // The second binding is the same texture under names already defined.
        #expect(preamble == Self.globals + Self.helpers("HOOKED", 0) + Self.helpers("MAIN", 0) + Self.helpers("MAINPRESUB", 0))
    }

    @Test("A compute pass gets out_image; user textures are plain samplers with NAME_tex")
    func compute() throws {
        let shader = try UserShader(parsing: ShaderCorpus.ravu, language: .glsl)
        let preamble = UserShaderGLSL.preamble(for: shader.passes[0], stage: "LUMA", in: shader)
        #expect(preamble == Self.globals + "#define out_image flow_out_image\n" + Self.helpers("HOOKED", 0) + Self.helpers("LUMA", 0)
            + "#define ravu_lut3 flow_tex1\n#define ravu_lut3_tex(pos) textureLod(ravu_lut3, pos, 0.0)\n")
    }

    @Test("Parameters by mode, and buffers define nothing")
    func parameters() throws {
        let shader = try UserShader(parsing: ShaderCorpus.parameters, language: .glsl)
        let parameters = """
        #define strength flow_param_strength
        #define mode flow_param_mode
        #define fast 0
        #define quality 1
        #define taps 6
        const uint radius = 3u;
        #define seed flow_param_seed

        """
        let preamble = UserShaderGLSL.preamble(for: shader.passes[0], stage: "MAIN", in: shader, parameterValues: ["taps": 6, "radius": 3])
        #expect(preamble == Self.globals + parameters + Self.helpers("HOOKED", 0) + Self.helpers("MAIN", 0) + Self.helpers("MAINPRESUB", 0))
    }

    @Test("Constant literals by type", arguments: [("float", "0.5", "0.5"), ("float", "2", "2.0"), ("int", "-3", "-3"), ("uint", "7", "7u")])
    func literals(type: String, value: String, literal: String) throws {
        let shader = try UserShader(parsing: "//!PARAM k\n//!TYPE CONSTANT \(type)\n\(value)\n\n//!HOOK MAIN\n", language: .glsl)
        let preamble = UserShaderGLSL.preamble(for: shader.passes[0], stage: "MAIN", in: shader)
        #expect(preamble.contains("const \(type) k = \(literal);\n"))
    }

    @Test("Values outside the range are normalized, not trusted")
    func unnormalized() throws {
        let shader = try UserShader(parsing: ShaderCorpus.parameters, language: .glsl)
        let values = ["taps": Double.nan, "radius": .infinity]
        let preamble = UserShaderGLSL.preamble(for: shader.passes[0], stage: "MAIN", in: shader, parameterValues: values)
        #expect(preamble.contains("#define taps 4\n"))
        #expect(preamble.contains("const uint radius = 4u;\n"))
    }
}
