import Metal
import spirv_cross

extension SPIRVModule {
    /// SPIRV-Cross's MSL for this module, with the MSL bindings it assigned.
    func translateToMSL(stage: GLSLStage, entryPoint: String) throws(GLSLError) -> MSLShader {
        var context: spvc_context?
        guard spvc_context_create(&context) == SPVC_SUCCESS, let context else {
            throw .translate(message: "cannot create a SPIRV-Cross context")
        }
        defer { spvc_context_destroy(context) }
        return try MSLTranslator(context: context).translate(words, stage: stage, entryPoint: entryPoint)
    }
}

/// One translation; everything it allocates belongs to `context`.
private struct MSLTranslator {
    let context: spvc_context

    /// SPIRV-Cross encodes an MSL version as major × 10000 + minor × 100; 4.0 is what macOS 26 compiles.
    private static let mslVersion: UInt32 = 40_000

    func translate(_ words: [UInt32], stage: GLSLStage, entryPoint: String) throws(GLSLError) -> MSLShader {
        var ir: spvc_parsed_ir?
        try check(words.withUnsafeBufferPointer { spvc_context_parse_spirv(context, $0.baseAddress, $0.count, &ir) })
        var created: spvc_compiler?
        try check(spvc_context_create_compiler(context, SPVC_BACKEND_MSL, ir, SPVC_CAPTURE_MODE_TAKE_OWNERSHIP, &created))
        guard let compiler = created else { throw .translate(message: "cannot create the MSL compiler") }

        var options: spvc_compiler_options?
        try check(spvc_compiler_create_compiler_options(compiler, &options))
        try check(spvc_compiler_options_set_uint(options, SPVC_COMPILER_OPTION_MSL_VERSION, Self.mslVersion))
        try check(spvc_compiler_options_set_uint(options, SPVC_COMPILER_OPTION_MSL_PLATFORM, SPVC_MSL_PLATFORM_MACOS.rawValue))
        // MSL's texture_buffer; otherwise SPIRV-Cross emulates texel buffers with 2D textures of a fixed width.
        try check(spvc_compiler_options_set_bool(options, SPVC_COMPILER_OPTION_MSL_TEXTURE_BUFFER_NATIVE, 1))
        try check(spvc_compiler_install_compiler_options(compiler, options))
        let model = stage.executionModel
        try check(spvc_compiler_rename_entry_point(compiler, "main", entryPoint, model))
        let declarations = try Declarations(compiler: compiler, translator: self)
        var source: UnsafePointer<CChar>?
        try check(spvc_compiler_compile(compiler, &source))
        guard let source, let name = spvc_compiler_get_cleansed_entry_point_name(compiler, entryPoint, model) else {
            throw .translate(message: lastError)
        }

        // Bindings exist only after compiling, and only for resources the entry point uses.
        let bound = { (index: UInt32) -> Int? in index == Self.unbound ? nil : Int(index) }
        let binding = { (id: spvc_variable_id) in bound(spvc_compiler_msl_get_automatic_resource_binding(compiler, id)) }
        return MSLShader(
            source: String(cString: source),
            entryPoint: String(cString: name),
            textures: declarations.textures.compactMap { texture in
                binding(texture.id).map { textureIndex in
                    // A combined `samplerBuffer` has no sampler in MSL.
                    let sampler = texture.sampled
                        ? bound(spvc_compiler_msl_get_automatic_resource_binding_secondary(compiler, texture.id)) : nil
                    return MSLShader.Texture(
                        name: texture.name,
                        textureType: texture.textureType,
                        textureIndex: textureIndex,
                        samplerIndex: sampler,
                        access: texture.storage.map { storageAccess(compiler, texture.id, $0) } ?? .readOnly
                    )
                }
            }.sorted { $0.textureIndex < $1.textureIndex },
            samplers: declarations.samplers.compactMap { sampler in
                binding(sampler.id).map { MSLShader.Sampler(name: sampler.name, index: $0) }
            }.sorted { $0.index < $1.index },
            buffers: declarations.buffers.compactMap { buffer in
                binding(buffer.id).map {
                    MSLShader.Buffer(name: buffer.name, kind: buffer.kind, index: $0, size: buffer.size, members: buffer.members)
                }
            }.sorted { $0.index < $1.index },
            threadsPerThreadgroup: stage == .compute ? threadsPerThreadgroup(compiler) : nil
        )
    }

    /// `spvc_compiler_msl_get_automatic_resource_binding` for a resource without an MSL binding.
    private static let unbound = UInt32.max

    var lastError: String { String(cString: spvc_context_get_last_error_string(context)) }

    func check(_ result: spvc_result) throws(GLSLError) {
        guard result == SPVC_SUCCESS else { throw .translate(message: lastError) }
    }

    /// The access SPIRV-Cross gives a storage image in MSL (`CompilerMSL::image_type_glsl`), read after compiling:
    /// compiling marks an image the shader only writes `NonReadable`.
    private func storageAccess(_ compiler: spvc_compiler, _ id: spvc_variable_id, _ type: spvc_type) -> MTLBindingAccess {
        switch spvc_type_get_image_access_qualifier(type) {
        case SpvAccessQualifierReadOnly: return .readOnly
        case SpvAccessQualifierWriteOnly: return .writeOnly
        case SpvAccessQualifierReadWrite: return .readWrite
        default:
            if spvc_compiler_has_decoration(compiler, id, SpvDecorationNonWritable) != 0 { return .readOnly }
            return spvc_compiler_has_decoration(compiler, id, SpvDecorationNonReadable) != 0 ? .writeOnly : .readWrite
        }
    }

    private func threadsPerThreadgroup(_ compiler: spvc_compiler) -> MTLSize {
        let size = (0..<3).map {
            Int(spvc_compiler_get_execution_mode_argument_by_index(compiler, SpvExecutionModeLocalSize, UInt32($0)))
        }
        return MTLSize(width: size[0], height: size[1], depth: size[2])
    }
}

/// Resources as GLSL declares them, read before compiling: compiling renames identifiers that clash with MSL
/// (`bias` becomes `bias0`), and callers know the GLSL names.
private struct Declarations {
    struct Texture {
        let id: spvc_variable_id
        let name: String
        let textureType: MTLTextureType
        /// A combined image sampler, which has a sampler binding too.
        let sampled: Bool
        /// The type of a storage image, whose access compiling decides.
        let storage: spvc_type?
    }

    struct Sampler {
        let id: spvc_variable_id
        let name: String
    }

    struct Buffer {
        let id: spvc_variable_id
        let name: String
        let kind: MSLShader.BufferKind
        let size: Int
        let members: [MSLShader.Member]
    }

    private(set) var textures: [Texture] = []
    private(set) var samplers: [Sampler] = []
    private(set) var buffers: [Buffer] = []
    private let compiler: spvc_compiler
    private let translator: MSLTranslator
    private let resources: spvc_resources

    init(compiler: spvc_compiler, translator: MSLTranslator) throws(GLSLError) {
        var resources: spvc_resources?
        try translator.check(spvc_compiler_create_shader_resources(compiler, &resources))
        guard let resources else { throw .translate(message: translator.lastError) }
        self.compiler = compiler
        self.translator = translator
        self.resources = resources

        for kind in [SPVC_RESOURCE_TYPE_SAMPLED_IMAGE, SPVC_RESOURCE_TYPE_SEPARATE_IMAGE, SPVC_RESOURCE_TYPE_STORAGE_IMAGE] {
            for resource in try list(kind) {
                let type = try typeHandle(resource.type_id)
                try textures.append(Texture(
                    id: resource.id,
                    name: String(cString: resource.name),
                    textureType: textureType(type),
                    sampled: kind == SPVC_RESOURCE_TYPE_SAMPLED_IMAGE,
                    storage: kind == SPVC_RESOURCE_TYPE_STORAGE_IMAGE ? type : nil
                ))
            }
        }
        samplers = try list(SPVC_RESOURCE_TYPE_SEPARATE_SAMPLERS).map {
            Sampler(id: $0.id, name: String(cString: $0.name))
        }
        let kinds: [(spvc_resource_type, MSLShader.BufferKind)] = [
            (SPVC_RESOURCE_TYPE_UNIFORM_BUFFER, .uniform),
            (SPVC_RESOURCE_TYPE_STORAGE_BUFFER, .storage),
            (SPVC_RESOURCE_TYPE_PUSH_CONSTANT, .pushConstant),
        ]
        for (type, kind) in kinds {
            for resource in try list(type) {
                let block = try typeHandle(resource.base_type_id)
                var size = 0
                try translator.check(spvc_compiler_get_declared_struct_size(compiler, block, &size))
                try buffers.append(Buffer(
                    id: resource.id,
                    // The block's type name: SPIRV-Cross names push constants by their instance instead.
                    name: String(cString: spvc_compiler_get_name(compiler, resource.base_type_id)),
                    kind: kind,
                    size: size,
                    members: members(of: block, id: resource.base_type_id)
                ))
            }
        }
    }

    private func list(_ type: spvc_resource_type) throws(GLSLError) -> UnsafeBufferPointer<spvc_reflected_resource> {
        var list: UnsafePointer<spvc_reflected_resource>?
        var count = 0
        try translator.check(spvc_resources_get_resource_list_for_type(resources, type, &list, &count))
        return UnsafeBufferPointer(start: list, count: count)
    }

    private func typeHandle(_ id: spvc_type_id) throws(GLSLError) -> spvc_type {
        guard let type = spvc_compiler_get_type_handle(compiler, id) else { throw .translate(message: translator.lastError) }
        return type
    }

    private func members(of block: spvc_type, id: spvc_type_id) throws(GLSLError) -> [MSLShader.Member] {
        var members: [MSLShader.Member] = []
        for index in 0..<spvc_type_get_num_member_types(block) {
            let type = try typeHandle(spvc_type_get_member_type(block, index))
            var offset: UInt32 = 0
            var size = 0
            try translator.check(spvc_compiler_type_struct_member_offset(compiler, block, index, &offset))
            try translator.check(spvc_compiler_get_declared_struct_member_size(compiler, block, index, &size))
            var array: MSLShader.ArrayLayout?
            let dimensions = spvc_type_get_num_array_dimensions(type)
            if dimensions > 0 {
                var stride: UInt32 = 0
                try translator.check(spvc_compiler_type_struct_member_array_stride(compiler, block, index, &stride))
                // SPIRV-Cross lists dimensions innermost first.
                let length = Int(spvc_type_get_array_dimension(type, dimensions - 1))
                array = MSLShader.ArrayLayout(length: length, stride: Int(stride))
            }
            var matrixStride: Int?
            if spvc_type_get_columns(type) > 1 {
                var stride: UInt32 = 0
                try translator.check(spvc_compiler_type_struct_member_matrix_stride(compiler, block, index, &stride))
                matrixStride = Int(stride)
            }
            members.append(MSLShader.Member(
                name: String(cString: spvc_compiler_get_member_name(compiler, id, index)),
                offset: Int(offset),
                size: size,
                dataType: dataType(type),
                matrixStride: matrixStride,
                array: array
            ))
        }
        return members
    }

    private func dataType(_ type: spvc_type) -> MTLDataType {
        let base = spvc_type_get_basetype(type)
        if base == SPVC_BASETYPE_STRUCT { return .struct }
        let rows = Int(spvc_type_get_vector_size(type))
        let columns = Int(spvc_type_get_columns(type))
        guard (1...4).contains(rows) else { return .none }
        if columns > 1 {
            guard (2...4).contains(columns), rows >= 2 else { return .none }
            let matrices: [[MTLDataType]]? = switch base {
            case SPVC_BASETYPE_FP32: Self.floatMatrices
            case SPVC_BASETYPE_FP16: Self.halfMatrices
            default: nil
            }
            return matrices?[columns - 2][rows - 2] ?? .none
        }
        return Self.vectors[base.rawValue]?[rows - 1] ?? .none
    }

    private static let vectors: [UInt32: [MTLDataType]] = [
        SPVC_BASETYPE_FP32.rawValue: [.float, .float2, .float3, .float4],
        SPVC_BASETYPE_FP16.rawValue: [.half, .half2, .half3, .half4],
        SPVC_BASETYPE_INT32.rawValue: [.int, .int2, .int3, .int4],
        SPVC_BASETYPE_UINT32.rawValue: [.uint, .uint2, .uint3, .uint4],
        SPVC_BASETYPE_INT16.rawValue: [.short, .short2, .short3, .short4],
        SPVC_BASETYPE_UINT16.rawValue: [.ushort, .ushort2, .ushort3, .ushort4],
        SPVC_BASETYPE_INT8.rawValue: [.char, .char2, .char3, .char4],
        SPVC_BASETYPE_UINT8.rawValue: [.uchar, .uchar2, .uchar3, .uchar4],
        SPVC_BASETYPE_INT64.rawValue: [.long, .long2, .long3, .long4],
        SPVC_BASETYPE_UINT64.rawValue: [.ulong, .ulong2, .ulong3, .ulong4],
        SPVC_BASETYPE_BOOLEAN.rawValue: [.bool, .bool2, .bool3, .bool4],
    ]

    /// Indexed by columns − 2, then rows − 2, as Metal's `floatCxR`.
    private static let floatMatrices: [[MTLDataType]] = [
        [.float2x2, .float2x3, .float2x4],
        [.float3x2, .float3x3, .float3x4],
        [.float4x2, .float4x3, .float4x4],
    ]
    private static let halfMatrices: [[MTLDataType]] = [
        [.half2x2, .half2x3, .half2x4],
        [.half3x2, .half3x3, .half3x4],
        [.half4x2, .half4x3, .half4x4],
    ]

    private func textureType(_ type: spvc_type) throws(GLSLError) -> MTLTextureType {
        let arrayed = spvc_type_get_image_arrayed(type) != 0
        switch spvc_type_get_image_dimension(type) {
        case SpvDim1D: return arrayed ? .type1DArray : .type1D
        case SpvDim2D where spvc_type_get_image_multisampled(type) != 0: return arrayed ? .type2DMultisampleArray : .type2DMultisample
        case SpvDim2D: return arrayed ? .type2DArray : .type2D
        case SpvDim3D: return .type3D
        case SpvDimCube: return arrayed ? .typeCubeArray : .typeCube
        case SpvDimBuffer: return .typeTextureBuffer
        case let dimension: throw .translate(message: "unsupported image dimension \(dimension.rawValue)")
        }
    }
}

private extension GLSLStage {
    var executionModel: SpvExecutionModel {
        switch self {
        case .fragment: SpvExecutionModelFragment
        case .compute: SpvExecutionModelGLCompute
        }
    }
}
