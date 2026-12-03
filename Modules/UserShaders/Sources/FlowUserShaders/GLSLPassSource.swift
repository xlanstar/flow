/// The GLSL compute shader of one `.glsl` pass at one hook: declarations of what the mpv preamble maps to, the
/// preamble, the body, and a `main` that runs `hook()` (docs/architecture/modules.md#usershaders). A pass without
/// `//!COMPUTE` writes `hook()`'s pixel, one thread per output pixel.
enum GLSLPassSource {
    static func source(_ context: UserShaderPassContext) throws(UserShaderBuildError) -> String {
        let layout = context.layout
        let bindings = context.bindings
        let threads = context.compute.map { ($0.threadsWidth, $0.threadsHeight) } ?? UserShaderPassContext.fragmentThreads
        var lines = [
            "#version 450",
            "layout(local_size_x = \(threads.0), local_size_y = \(threads.1)) in;",
            // `FlowFrameInfo` of Shaders/Include/Flow/ShaderABI.h, laid out as std140 lays it out.
            "struct FlowFrameInfo { vec4 size; vec2 textureOffset; uint frame; float random; int transfer; };",
            "layout(std140) uniform FlowPassUniforms {",
            "    FlowFrameInfo flow_info;",
        ]
        lines += layout.members(vector: "vec4") { name in Self.scalar(of: context.shader, parameter: name) }.map { "    " + $0 }
        lines.append("};")
        lines.append("vec2 flow_out_size;")
        for (index, binding) in bindings.enumerated() {
            switch binding {
            case .hooked, .texture: lines += textureDeclarations(index, layout: layout)
            case .userTexture(let name):
                guard let texture = context.shader.textures.first(where: { $0.name == name }), !texture.isStorage else {
                    throw .unsupported("//!TEXTURE \(name) with //!STORAGE")
                }
                lines.append("uniform \(samplerType(of: texture)) \(UserShaderGLSL.Identifier.texture(index));")
            case .buffer(let name): throw .unsupported("//!BUFFER \(name)")
            }
        }
        lines += [
            "uniform writeonly image2D flow_out_image;",
            "#define flow_frame int(flow_info.frame)",
            "#define flow_random flow_info.random",
            "#define flow_input_size flow_info.size.xy",
            "#define flow_target_size flow_info.size.zw",
            "#define flow_tex_offset flow_info.textureOffset",
        ]
        lines.append(linearization)
        lines.append(context.preamble)
        lines.append("#line \(context.pass.bodyLine)")
        lines.append(context.pass.body)
        lines.append("#line 1000000")
        lines.append("void main() {")
        lines.append("    ivec2 id = ivec2(gl_GlobalInvocationID.xy);")
        lines.append("    flow_out_size = vec2(imageSize(flow_out_image));")
        for (index, binding) in bindings.enumerated() {
            switch binding {
            case .hooked, .texture: lines.append("    flow_pos\(index) = flow_map\(index)(id);")
            case .userTexture, .buffer: continue
            }
        }
        if context.pass.compute != nil {
            lines.append("    hook();")
        } else {
            lines.append("    if (any(greaterThanEqual(id, imageSize(flow_out_image)))) return;")
            lines.append("    imageStore(flow_out_image, id, hook());")
        }
        lines.append("}")
        return lines.joined(separator: "\n") + "\n"
    }

    /// GLSL type of a uniform parameter.
    static func scalar(of shader: UserShader, parameter name: String) -> String {
        shader.parameters.first { $0.name == name }?.type.rawValue ?? "float"
    }

    /// `sampler2D` and the like for a constant `//!TEXTURE`, by its dimensions and kind.
    private static func samplerType(of texture: UserShaderTexture) -> String {
        let prefix = switch texture.format.kind {
        case .uint: "u"
        case .sint: "i"
        case .unorm, .snorm, .float: ""
        }
        return "\(prefix)sampler\(texture.size.count)D"
    }

    private static func textureDeclarations(_ index: Int, layout: UserShaderUniformLayout) -> [String] {
        let shift = layout.shift(index, prefix: "")
        return [
            "uniform sampler2D flow_tex\(index);",
            "vec2 flow_pos\(index);",
            "#define flow_size\(index) vec2(textureSize(flow_tex\(index), 0))",
            "#define flow_pt\(index) (vec2(1.0) / flow_size\(index))",
            "#define flow_off\(index) (-\(shift) * flow_size\(index))",
            "#define flow_mul\(index) \(layout.multiplier(index, prefix: ""))",
            "vec2 flow_map\(index)(ivec2 id) { return (vec2(id) + 0.5) / flow_out_size + \(shift); }",
        ]
    }

    /// mpv `linearize` and `delinearize` as Shaders/Include/Flow/Color.h's `flow::linearize`: between the source's
    /// transfer function and display light, 1 = SDR white, at every hook, as libplacebo's.
    // FLOW_TRANSFER_PQ is 2, FLOW_TRANSFER_HLG 3.
    private static let linearization = """
    const float flow_pq_m1 = 0.1593017578125, flow_pq_m2 = 78.84375;
    const float flow_pq_c1 = 0.8359375, flow_pq_c2 = 18.8515625, flow_pq_c3 = 18.6875;
    const float flow_hlg_a = 0.17883277, flow_hlg_b = 0.28466892, flow_hlg_c = 0.55991073;
    const float flow_white = 203.0 / 10000.0;
    const vec3 flow_bt2020 = vec3(0.2627, 0.6780, 0.0593);
    vec4 flow_linearize(vec4 color) {
        vec3 rgb = color.rgb;
        if (flow_info.transfer == 2) {
            vec3 p = pow(clamp(rgb, 0.0, 1.0), vec3(1.0 / flow_pq_m2));
            rgb = pow(max(p - flow_pq_c1, 0.0) / (flow_pq_c2 - flow_pq_c3 * p), vec3(1.0 / flow_pq_m1)) / flow_white;
        } else if (flow_info.transfer == 3) {
            vec3 e = clamp(rgb, 0.0, 1.0);
            vec3 scene = mix((exp((e - flow_hlg_c) / flow_hlg_a) + flow_hlg_b) / 12.0, e * e / 3.0, lessThanEqual(e, vec3(0.5)));
            rgb = 0.1 * pow(max(dot(scene, flow_bt2020), 1e-6), 0.2) * scene / flow_white;
        } else {
            rgb = pow(max(rgb, 0.0), vec3(2.4));
        }
        return vec4(rgb, color.a);
    }
    vec4 flow_delinearize(vec4 color) {
        vec3 light = max(color.rgb, 0.0);
        vec3 rgb;
        if (flow_info.transfer == 2) {
            vec3 y = pow(light * flow_white, vec3(flow_pq_m1));
            rgb = pow((flow_pq_c1 + flow_pq_c2 * y) / (1.0 + flow_pq_c3 * y), vec3(flow_pq_m2));
        } else if (flow_info.transfer == 3) {
            vec3 f = light * flow_white * 10.0;
            vec3 scene = f * pow(max(dot(f, flow_bt2020), 1e-6), -1.0 / 6.0);
            rgb = mix(flow_hlg_a * log(max(12.0 * scene - flow_hlg_b, 1e-6)) + flow_hlg_c, sqrt(3.0 * scene), lessThanEqual(scene, vec3(1.0 / 12.0)));
        } else {
            rgb = pow(light, vec3(1.0 / 2.4));
        }
        return vec4(rgb, color.a);
    }
    """
}
