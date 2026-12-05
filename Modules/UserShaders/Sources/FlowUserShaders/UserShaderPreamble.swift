/// The mpv built-ins a `.glsl` pass expects, as `#define`s of identifiers the runtime declares.
public enum UserShaderGLSL {
    /// Identifiers the preamble maps the mpv names to. `binding` is the index in `UserShader.bindings(of:)`; the
    /// runtime declares each with the GLSL type noted and sets its value.
    public enum Identifier {
        /// The bound texture: `sampler1D`／`sampler2D`／`sampler3D`, or an image for a storage `//!TEXTURE`.
        public static func texture(_ binding: Int) -> String { "flow_tex\(binding)" }
        /// `.metal`: the sampler of a constant `//!TEXTURE`, with its `//!FILTER` and `//!BORDER`.
        public static func sampler(_ binding: Int) -> String { "flow_smp\(binding)" }
        /// `vec2`: the texture coordinate of this invocation's output pixel in the bound texture (mpv `NAME_pos`).
        public static func position(_ binding: Int) -> String { "flow_pos\(binding)" }
        /// `vec2 (ivec2 id)`: a function from an output pixel to the bound texture's coordinate (mpv `NAME_map`).
        public static func map(_ binding: Int) -> String { "flow_map\(binding)" }
        /// `vec2`: the bound texture's size in texels.
        public static func size(_ binding: Int) -> String { "flow_size\(binding)" }
        /// `vec2`: 1 / size.
        public static func pixelSize(_ binding: Int) -> String { "flow_pt\(binding)" }
        /// `vec2`: where the bound texture sits in the hooked one's coordinates, in pixels (mpv `NAME_off`).
        public static func offset(_ binding: Int) -> String { "flow_off\(binding)" }
        /// `float`: scales sampled values to the 0…1 range (mpv `NAME_mul`).
        public static func multiplier(_ binding: Int) -> String { "flow_mul\(binding)" }
        /// The `//!PARAM`'s scalar type, for `variable` and `dynamic` parameters.
        public static func parameter(_ name: String) -> String { "flow_param_\(name)" }
        /// `int`: frames rendered since the shader was loaded.
        public static let frame = "flow_frame"
        /// `float`: a new random value in 0…1 each frame.
        public static let random = "flow_random"
        /// `vec2`: the size of the source picture.
        public static let inputSize = "flow_input_size"
        /// `vec2`: the size of the output picture.
        public static let targetSize = "flow_target_size"
        /// `vec2`: the source crop's origin.
        public static let textureOffset = "flow_tex_offset"
        /// `image2D`: what a `//!COMPUTE` pass writes with `imageStore`.
        public static let outputImage = "flow_out_image"
        /// `vec4 (vec4)`: from the hooked texture's transfer function to linear light, and back.
        public static let linearize = "flow_linearize"
        public static let delinearize = "flow_delinearize"
    }

    /// The `#define`s and constants that go before `pass.body` when it runs on `stage` (the `//!HOOK` name that fired).
    /// `parameterValues` (normalized like `UserShaderParameter.value(_:)`) set `CONSTANT` and `DEFINE` parameters; a
    /// change to them changes the preamble, the rest are uniforms.
    public static func preamble(
        for pass: UserShaderPass,
        stage: String,
        in shader: UserShader,
        parameterValues: [String: Double] = [:]
    ) -> String {
        var lines = [
            "#define frame \(Identifier.frame)",
            "#define random \(Identifier.random)",
            "#define input_size \(Identifier.inputSize)",
            "#define target_size \(Identifier.targetSize)",
            "#define tex_offset \(Identifier.textureOffset)",
            "#define linearize \(Identifier.linearize)",
            "#define delinearize \(Identifier.delinearize)",
        ]
        if pass.compute != nil { lines.append("#define out_image \(Identifier.outputImage)") }
        for parameter in shader.parameters {
            lines += declaration(of: parameter, value: parameter.normalized(parameterValues[parameter.name]))
        }
        // A name bound twice keeps its first binding: a second #define of it would not compile.
        var defined: Set<String> = []
        for (index, binding) in shader.bindings(of: pass).enumerated() {
            let names: [String]
            switch binding {
            case .hooked: names = ["HOOKED"] + aliases(of: stage)
            case .texture(let name): names = aliases(of: name)
            case .userTexture(let name):
                if let texture = shader.textures.first(where: { $0.name == name }), defined.insert(name).inserted {
                    lines += helpers(of: texture, binding: index, language: shader.language)
                }
                continue
            // Its variables are in scope by name.
            case .buffer: continue
            }
            for name in names where defined.insert(name).inserted {
                lines += helpers(of: name, binding: index)
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// libplacebo treats `MAIN` and `MAINPRESUB` as one texture.
    private static func aliases(of name: String) -> [String] {
        ["MAIN", "MAINPRESUB"].contains(name) ? ["MAIN", "MAINPRESUB"] : [name]
    }

    /// `NAME` for a `//!TEXTURE`; for a constant one also `NAME_tex(pos)`, which samples with its `//!FILTER` and
    /// `//!BORDER`. A storage one is an image in GLSL and a `read_write` texture in MSL.
    private static func helpers(of texture: UserShaderTexture, binding: Int, language: UserShaderLanguage) -> [String] {
        let name = texture.name
        var lines = ["#define \(name) \(Identifier.texture(binding))"]
        guard !texture.isStorage else { return lines }
        switch language {
        case .glsl:
            lines.append("#define \(name)_tex(pos) textureLod(\(name), pos, 0.0)")
        case .metal:
            // MSL's 1D textures have no mipmaps, so no level.
            let level = texture.size.count == 1 ? "" : ", level(0)"
            lines.append("#define \(name)_tex(pos) \(name).sample(\(Identifier.sampler(binding)), pos\(level))")
        }
        return lines
    }

    /// mpv's `NAME_*` for a bound hook or `//!SAVE` texture; sampling ignores rotation, as libplacebo.
    private static func helpers(of name: String, binding: Int) -> [String] {
        [
            "#define \(name)_raw \(Identifier.texture(binding))",
            "#define \(name)_pos \(Identifier.position(binding))",
            "#define \(name)_map \(Identifier.map(binding))",
            "#define \(name)_size \(Identifier.size(binding))",
            "#define \(name)_pt \(Identifier.pixelSize(binding))",
            "#define \(name)_off \(Identifier.offset(binding))",
            "#define \(name)_mul \(Identifier.multiplier(binding))",
            "#define \(name)_rot mat2(1.0, 0.0, 0.0, 1.0)",
            "#define \(name)_tex(pos) (\(name)_mul * vec4(textureLod(\(name)_raw, pos, 0.0)))",
            "#define \(name)_texOff(off) \(name)_tex(\(name)_pos + \(name)_pt * vec2(off))",
            "#define \(name)_gather(pos, c) (\(name)_mul * vec4(textureGather(\(name)_raw, pos, c)))",
        ]
    }

    private static func declaration(of parameter: UserShaderParameter, value: Double) -> [String] {
        var lines = switch parameter.mode {
        case .variable, .dynamic: ["#define \(parameter.name) \(Identifier.parameter(parameter.name))"]
        case .constant: ["const \(parameter.type.rawValue) \(parameter.name) = \(literal(value, of: parameter.type));"]
        case .define: ["#define \(parameter.name) \(Int(value))"]
        }
        for (index, choice) in parameter.choices.enumerated() {
            lines.append("#define \(choice) \(index)")
        }
        return lines
    }

    private static func literal(_ value: Double, of type: UserShaderParameter.ValueType) -> String {
        switch type {
        case .float: "\(value)"
        case .int: "\(Int(value))"
        case .uint: "\(Int(value))u"
        }
    }
}
