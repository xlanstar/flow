import glslang

/// glslang's process-wide tables, built once and kept for the process's life.
private let glslangProcess: Void = { _ = glslang_initialize_process() }()

/// GLSL compiled by glslang to SPIR-V for Vulkan 1.2.
struct SPIRVModule {
    let words: [UInt32]

    init(glsl source: String, stage: GLSLStage, defines: [String: String]) throws(GLSLError) {
        glslangProcess
        // Sorted, so equal inputs give equal SPIR-V.
        let preamble = defines.sorted { $0.key < $1.key }.map { "#define \($0.key) \($0.value)\n" }.joined()
        let result = source.withCString { code in
            preamble.withCString { preamble in
                GLSLCompiler.defaultUniformBlockName.withCString { blockName in
                    Self.compile(code: code, preamble: preamble, blockName: blockName, stage: stage.glslang)
                }
            }
        }
        words = try result.get()
    }

    /// glslang keeps the C strings it is given without copying them, so they outlive every call here.
    private static func compile(
        code: UnsafePointer<CChar>,
        preamble: UnsafePointer<CChar>,
        blockName: UnsafePointer<CChar>,
        stage: glslang_stage_t
    ) -> Result<[UInt32], GLSLError> {
        var input = glslang_input_t()
        input.language = GLSLANG_SOURCE_GLSL
        input.stage = stage
        input.client = GLSLANG_CLIENT_VULKAN
        input.client_version = GLSLANG_TARGET_VULKAN_1_2
        input.target_language = GLSLANG_TARGET_SPV
        input.target_language_version = GLSLANG_TARGET_SPV_1_5
        input.code = code
        input.default_version = 450
        input.default_profile = GLSLANG_NO_PROFILE
        input.messages = messages
        input.resource = glslang_default_resource()
        // Refuses `#include`: without callbacks glslang reads files from disk.
        input.callbacks.include_system = { _, _, _, _ in nil }
        input.callbacks.include_local = { _, _, _, _ in nil }

        guard let shader = glslang_shader_create(&input) else { return .failure(.compile(log: "")) }
        defer { glslang_shader_delete(shader) }
        let options = GLSLANG_SHADER_AUTO_MAP_BINDINGS.rawValue | GLSLANG_SHADER_AUTO_MAP_LOCATIONS.rawValue
            | GLSLANG_SHADER_VULKAN_RULES_RELAXED.rawValue
        glslang_shader_set_options(shader, Int32(options))
        glslang_shader_set_preamble(shader, preamble)
        glslang_shader_set_default_uniform_block_name(shader, blockName)
        guard glslang_shader_preprocess(shader, &input) != 0, glslang_shader_parse(shader, &input) != 0 else {
            return .failure(.compile(log: String(cString: glslang_shader_get_info_log(shader))))
        }

        let program = glslang_program_create()
        defer { glslang_program_delete(program) }
        glslang_program_add_shader(program, shader)
        guard glslang_program_link(program, Int32(messages.rawValue)) != 0, glslang_program_map_io(program) != 0 else {
            return .failure(.link(log: String(cString: glslang_program_get_info_log(program))))
        }
        glslang_program_SPIRV_generate(program, stage)
        let count = glslang_program_SPIRV_get_size(program)
        guard count > 0, let words = glslang_program_SPIRV_get_ptr(program) else {
            return .failure(.link(log: String(cString: glslang_program_get_info_log(program))))
        }
        return .success(Array(UnsafeBufferPointer(start: words, count: count)))
    }

    private static let messages = glslang_messages_t(GLSLANG_MSG_SPV_RULES_BIT.rawValue | GLSLANG_MSG_VULKAN_RULES_BIT.rawValue)
}

private extension GLSLStage {
    var glslang: glslang_stage_t {
        switch self {
        case .fragment: GLSLANG_STAGE_FRAGMENT
        case .compute: GLSLANG_STAGE_COMPUTE
        }
    }
}
