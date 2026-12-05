import Metal

/// The MSL of one `.metal` pass at one hook (docs/architecture/modules.md#usershaders): the Shader ABI's text, then a
/// struct holding what the pass reads, with the mpv preamble and the body inside it, so `hook()` and its helpers see
/// `HOOKED_tex`, `frame`, and the parameters by name as in GLSL; then a kernel that fills the struct and runs `hook()`.
/// Bindings are fixed: the uniforms at buffer 0, binding `i` at texture `i` (and a constant `//!TEXTURE`'s sampler at
/// sampler `i`), the output after them. `//!BUFFER` has no MSL layout yet.
enum MSLPassSource {
    static func program(
        _ context: UserShaderPassContext,
        abi: String,
        device: any MTLDevice
    ) throws(UserShaderBuildError) -> UserShaderProgram {
        let layout = context.layout
        let bindings = context.bindings
        // A constant `//!TEXTURE` or a storage one, which MSL declares `read_write`.
        var userTextures: [Int: UserShaderTexture] = [:]
        for (index, binding) in bindings.enumerated() {
            switch binding {
            case .hooked, .texture: continue
            case .userTexture(let name):
                guard let texture = context.shader.textures.first(where: { $0.name == name }) else { continue }
                if texture.isStorage, !UserShaderResources.canReadAndWrite(texture.format, device: device) {
                    throw .unsupported("//!TEXTURE \(name) in \(texture.format.glslImageFormat ?? "its format") with //!STORAGE in .metal")
                }
                userTextures[index] = texture
            case .buffer(let name): throw .unsupported("//!BUFFER \(name) in .metal")
            }
        }
        var lines = [abi, glslNames, "struct FlowPassUniforms {", "    flow::FlowFrameInfo flow_info;"]
        lines += layout.members(vector: "float4") { name in
            GLSLPassSource.scalar(of: context.shader, parameter: name)
        }.map { "    " + $0 }
        lines.append("};")
        lines += passMembers(context, userTextures: userTextures)
        lines.append(context.preamble)
        lines.append("#line \(context.pass.bodyLine)")
        lines.append(context.pass.body)
        lines.append("#line 1000000")
        lines.append("};")
        lines += kernel(bindings: bindings.count, userTextures: userTextures, compute: context.pass.compute != nil)
        let output = bindings.count
        return UserShaderProgram(
            source: lines.joined(separator: "\n") + "\n",
            entryPoint: UserShaderProgram.entryPoint,
            uniformBuffer: 0,
            textures: bindings.indices.map { index in
                let sampled = userTextures[index].map { !$0.isStorage } ?? false
                return UserShaderProgram.Texture(texture: index, sampler: sampled ? index : nil)
            },
            buffers: bindings.map { _ in nil },
            output: output,
            layout: layout,
            compute: context.compute
        )
    }

    /// The MSL type of a `//!TEXTURE`, by its dimensions and kind; `read_write` for a storage one.
    private static func textureType(of texture: UserShaderTexture) -> String {
        let scalar = switch texture.format.kind {
        case .uint: "uint"
        case .sint: "int"
        case .unorm, .snorm, .float: "float"
        }
        return "texture\(texture.size.count)d<\(scalar)\(texture.isStorage ? ", access::read_write" : "")>"
    }

    /// What `hook()` reads, as members of `FlowPass`: the uniforms, the textures with mpv's helpers, and the frame
    /// constants under the preamble's names.
    private static func passMembers(_ context: UserShaderPassContext, userTextures: [Int: UserShaderTexture]) -> [String] {
        let layout = context.layout
        var lines: [String] = []
        lines.append("struct FlowPass {")
        lines.append("    constant FlowPassUniforms *flow_u;")
        lines.append("    texture2d<float, access::write> flow_out_image;")
        lines.append("    float2 flow_out_size;")
        lines.append("    uint2 thread_position_in_grid;")
        lines.append("    uint2 thread_position_in_threadgroup;")
        lines.append("    uint2 threadgroup_position_in_grid;")
        for index in context.bindings.indices {
            if let texture = userTextures[index] {
                lines.append("    \(textureType(of: texture)) flow_tex\(index);")
                if !texture.isStorage { lines.append("    sampler flow_smp\(index);") }
                continue
            }
            let shift = layout.shift(index, prefix: "flow_u->")
            lines += [
                "    texture2d<float> flow_tex\(index);",
                "    float2 flow_pos\(index);",
                "#define flow_size\(index) float2(flow_tex\(index).get_width(), flow_tex\(index).get_height())",
                "#define flow_pt\(index) (1.0f / flow_size\(index))",
                "#define flow_off\(index) (-\(shift) * flow_size\(index))",
                "#define flow_mul\(index) \(layout.multiplier(index, prefix: "flow_u->"))",
                "    float2 flow_map\(index)(int2 id) const { return (float2(id) + 0.5f) / flow_out_size + \(shift); }",
            ]
        }
        for name in layout.parameters {
            lines.append("#define flow_param_\(name) flow_u->flow_param_\(name)")
        }
        lines += [
            "#define flow_frame int(flow_u->flow_info.frame)",
            "#define flow_random flow_u->flow_info.random",
            "#define flow_input_size flow_u->flow_info.size.xy",
            "#define flow_target_size flow_u->flow_info.size.zw",
            "#define flow_tex_offset flow_u->flow_info.textureOffset",
        ]
        lines += [
            "    float4 flow_linearize(float4 color) const { return float4(flow::linearize(color.rgb, flow_u->flow_info.transfer), color.a); }",
            "    float4 flow_delinearize(float4 color) const { return float4(flow::delinearize(color.rgb, flow_u->flow_info.transfer), color.a); }",
        ]
        return lines
    }

    private static func kernel(bindings: Int, userTextures: [Int: UserShaderTexture], compute: Bool) -> [String] {
        var parameters = ["constant FlowPassUniforms &flow_u [[buffer(0)]]"]
        for index in 0..<bindings {
            let type = userTextures[index].map(textureType) ?? "texture2d<float>"
            parameters.append("\(type) flow_tex\(index) [[texture(\(index))]]")
            if let texture = userTextures[index], !texture.isStorage { parameters.append("sampler flow_smp\(index) [[sampler(\(index))]]") }
        }
        parameters += [
            "texture2d<float, access::write> flow_out_image [[texture(\(bindings))]]",
            "uint2 grid [[thread_position_in_grid]]",
            "uint2 local [[thread_position_in_threadgroup]]",
            "uint2 group [[threadgroup_position_in_grid]]",
        ]
        var lines = ["[[kernel]] void \(UserShaderProgram.entryPoint)(" + parameters.joined(separator: ", ") + ") {"]
        lines += [
            "    FlowPass pass;",
            "    pass.flow_u = &flow_u;",
            "    pass.flow_out_image = flow_out_image;",
            "    pass.flow_out_size = float2(flow_out_image.get_width(), flow_out_image.get_height());",
            "    pass.thread_position_in_grid = grid;",
            "    pass.thread_position_in_threadgroup = local;",
            "    pass.threadgroup_position_in_grid = group;",
        ]
        for index in 0..<bindings {
            lines.append("    pass.flow_tex\(index) = flow_tex\(index);")
            if let texture = userTextures[index] {
                if !texture.isStorage { lines.append("    pass.flow_smp\(index) = flow_smp\(index);") }
            } else {
                lines.append("    pass.flow_pos\(index) = pass.flow_map\(index)(int2(grid));")
            }
        }
        if compute {
            lines.append("    pass.hook();")
        } else {
            lines.append("    if (any(float2(grid) >= pass.flow_out_size)) { return; }")
            lines.append("    flow_out_image.write(pass.hook(), grid);")
        }
        lines.append("}")
        return lines
    }

    /// GLSL's names for what the preamble's helpers call, so `.metal` bodies read like mpv's.
    private static let glslNames = """
    using namespace metal;
    typedef float2 vec2;
    typedef float3 vec3;
    typedef float4 vec4;
    typedef int2 ivec2;
    typedef int3 ivec3;
    typedef int4 ivec4;
    typedef uint2 uvec2;
    typedef uint3 uvec3;
    typedef uint4 uvec4;
    typedef float2x2 mat2;
    typedef float3x3 mat3;
    typedef float4x4 mat4;
    constexpr sampler flow_sampler(coord::normalized, filter::linear, address::clamp_to_edge);
    inline float4 textureLod(texture2d<float> texture, float2 position, float lod) {
        return texture.sample(flow_sampler, position, level(lod));
    }
    inline float4 textureGather(texture2d<float> texture, float2 position, int component) {
        switch (component) {
        case 1: return texture.gather(flow_sampler, position, int2(0), component::y);
        case 2: return texture.gather(flow_sampler, position, int2(0), component::z);
        case 3: return texture.gather(flow_sampler, position, int2(0), component::w);
        default: return texture.gather(flow_sampler, position, int2(0), component::x);
        }
    }
    """
}
