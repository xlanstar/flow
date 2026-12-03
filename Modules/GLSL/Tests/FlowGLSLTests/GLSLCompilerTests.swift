@testable import FlowGLSL
import Metal
import Testing

/// What FlowUserShaders defines before a LUMA hook (`sharpen.frag`).
let hookDefines = [
    "HOOKED_pos": "(gl_FragCoord.xy * HOOKED_pt)",
    "HOOKED_tex(pos)": "(HOOKED_mul * texture(HOOKED_raw, pos))",
]

struct GLSLCompilerTests {
    @Test func translatorVersionNamesBothLibraries() {
        let version = GLSLCompiler.translatorVersion
        #expect(version.hasPrefix("glslang ") && version.contains(", SPIRV-Cross "))
        #expect(!version.contains(" 0.0.0"))
    }

    @Test(.requiresMetal4) func fragmentHookBindsItsTextureAndLooseUniforms() throws {
        let shader = try GLSLCompiler.compile(
            shaderSource("sharpen.frag"),
            stage: .fragment,
            entryPoint: "sharpen",
            defines: hookDefines
        )

        #expect(shader.entryPoint == "sharpen")
        #expect(shader.threadsPerThreadgroup.map { [$0.width, $0.height, $0.depth] } == nil)
        // UNUSED_raw is declared but never sampled, so it has no binding.
        #expect(shader.textures == [
            MSLShader.Texture(name: "HOOKED_raw", textureType: .type2D, textureIndex: 0, samplerIndex: 0, access: .readOnly),
        ])
        #expect(shader.samplers.isEmpty)
        #expect(shader.buffers == [
            MSLShader.Buffer(name: GLSLCompiler.defaultUniformBlockName, kind: .uniform, index: 0, size: 48, members: [
                MSLShader.Member(name: "HOOKED_pt", offset: 0, size: 8, dataType: .float2, matrixStride: nil, array: nil),
                MSLShader.Member(name: "HOOKED_mul", offset: 8, size: 4, dataType: .float, matrixStride: nil, array: nil),
                MSLShader.Member(name: "strength", offset: 12, size: 4, dataType: .float, matrixStride: nil, array: nil),
                // std140 puts each column on 16 bytes.
                MSLShader.Member(name: "HOOKED_rot", offset: 16, size: 32, dataType: .float2x2, matrixStride: 16, array: nil),
            ]),
        ])
        try expectMetal(MetalCompiler().fragmentBindings(shader), toMatch: shader)
    }

    @Test(.requiresMetal4) func computePassBindsTexturesStorageImageAndStd140Block() throws {
        let shader = try GLSLCompiler.compile(shaderSource("convolution.comp"), stage: .compute, entryPoint: "convolve")

        let size = try #require(shader.threadsPerThreadgroup)
        let dimensions = [size.width, size.height, size.depth]
        #expect(dimensions == [8, 8, 1])
        #expect(shader.textures == [
            MSLShader.Texture(name: "HOOKED_raw", textureType: .type2D, textureIndex: 0, samplerIndex: 0, access: .readOnly),
            MSLShader.Texture(name: "FEATURE_raw", textureType: .type2D, textureIndex: 1, samplerIndex: 1, access: .readOnly),
            MSLShader.Texture(name: "out_image", textureType: .type2D, textureIndex: 2, samplerIndex: nil, access: .writeOnly),
        ])
        // std140: arrays and matrix columns on 16-byte strides.
        #expect(shader.buffers == [
            MSLShader.Buffer(name: "Params", kind: .uniform, index: 0, size: 216, members: [
                MSLShader.Member(name: "HOOKED_size", offset: 0, size: 8, dataType: .float2, matrixStride: nil, array: nil),
                MSLShader.Member(
                    name: "weights",
                    offset: 16,
                    size: 144,
                    dataType: .float,
                    matrixStride: nil,
                    array: MSLShader.ArrayLayout(length: 9, stride: 16)
                ),
                MSLShader.Member(name: "rotation", offset: 160, size: 48, dataType: .float3x3, matrixStride: 16, array: nil),
                MSLShader.Member(name: "offset", offset: 208, size: 8, dataType: .int2, matrixStride: nil, array: nil),
            ]),
        ])
        try expectMetal(MetalCompiler().computePipeline(shader).reflection?.bindings ?? [], toMatch: shader)
    }

    /// A 3D LUT as `//!TEXTURE` declares one, sampled through a separate sampler.
    @Test(.requiresMetal4) func separateSamplerBindsApartFromItsTexture() throws {
        let source = """
        layout(local_size_x = 4, local_size_y = 4, local_size_z = 4) in;
        uniform texture3D lut;
        uniform sampler lut_sampler;
        layout(rgba16f) uniform image3D graded;
        void main() {
            vec3 position = (vec3(gl_GlobalInvocationID) + 0.5) / vec3(imageSize(graded));
            imageStore(graded, ivec3(gl_GlobalInvocationID), texture(sampler3D(lut, lut_sampler), position));
        }
        """
        let shader = try GLSLCompiler.compile(source, stage: .compute, entryPoint: "grade")

        // Not in declaration order. `graded` has no `writeonly`, but the shader only writes it.
        #expect(shader.textures == [
            MSLShader.Texture(name: "graded", textureType: .type3D, textureIndex: 0, samplerIndex: nil, access: .writeOnly),
            MSLShader.Texture(name: "lut", textureType: .type3D, textureIndex: 1, samplerIndex: nil, access: .readOnly),
        ])
        #expect(shader.samplers == [MSLShader.Sampler(name: "lut_sampler", index: 0)])
        try expectMetal(MetalCompiler().computePipeline(shader).reflection?.bindings ?? [], toMatch: shader)
    }

    @Test(.requiresMetal4) func texelBufferHasNoSampler() throws {
        let source = """
        layout(local_size_x = 64) in;
        uniform samplerBuffer weights;
        layout(r32f) writeonly uniform image1D summed;
        void main() {
            int i = int(gl_GlobalInvocationID.x);
            imageStore(summed, i, texelFetch(weights, i) + texelFetch(weights, i + 1));
        }
        """
        let shader = try GLSLCompiler.compile(source, stage: .compute, entryPoint: "sum")

        let weights = try #require(shader.textures.first { $0.name == "weights" })
        #expect(weights.textureType == .typeTextureBuffer)
        // A combined image sampler, but MSL's texture_buffer takes no sampler.
        #expect(weights.samplerIndex == nil)
        try expectMetal(MetalCompiler().computePipeline(shader).reflection?.bindings ?? [], toMatch: shader)
    }

    /// The GPU reads each uniform where the reflection says it is, including a `float` packed after a `vec3` and the
    /// columns of a std140 `mat2`.
    @Test(.requiresMetal4) func uniformsWrittenAtReflectedOffsetsReachTheShader() throws {
        let shader = try GLSLCompiler.compile(shaderSource("uniforms.comp"), stage: .compute, entryPoint: "copy_uniforms")
        #expect(shader.buffers.map(\.kind) == [.storage, .uniform, .pushConstant])
        let metal = try MetalCompiler()
        let pipeline = try metal.computePipeline(shader)
        try expectMetal(pipeline.reflection?.bindings ?? [], toMatch: shader)

        // `values[]` in Output is runtime-sized: one float per uniform component the shader copies.
        let count = 18
        var buffers: [Int: any MTLBuffer] = [:]
        for block in shader.buffers {
            let length = max(block.size, count * MemoryLayout<Float>.stride)
            buffers[block.index] = metal.device.makeBuffer(length: length, options: .storageModeShared)
        }
        func write(_ values: [some BitwiseCopyable], to name: String, in blockName: String) throws {
            let block = try #require(shader.buffers.first { $0.name == blockName })
            let member = try #require(block.members.first { $0.name == name })
            let stride = member.array?.stride ?? member.matrixStride ?? MemoryLayout.stride(ofValue: values[0])
            let contents = try #require(buffers[block.index]).contents()
            for (index, value) in values.enumerated() {
                contents.storeBytes(of: value, toByteOffset: member.offset + index * stride, as: type(of: value))
            }
        }
        try write([Float(1.5)], to: "scale", in: "Params")
        try write([Float(2), 3, 4], to: "bias", in: "Params")
        try write([Float(5)], to: "gain", in: "Params")
        try write([Float(6), 7], to: "shift", in: "Params")
        try write([Int32(8)], to: "count", in: "Params")
        try write([Float(9), 10, 11], to: "table", in: "Params")
        try write([Float(12), 0, 0, 13], to: "tint", in: "Push")
        try write([UInt32(14)], to: "frame", in: "Push")
        try write([SIMD2<Float>(15, 16), SIMD2<Float>(17, 18)], to: "rot", in: "Params")

        try metal.dispatch(
            pipeline,
            buffers: buffers,
            threads: MTLSize(width: 1, height: 1, depth: 1),
            threadsPerThreadgroup: #require(shader.threadsPerThreadgroup)
        )
        let output = try #require(shader.buffers.first { $0.name == "Output" })
        let values = try #require(buffers[output.index]).contents().bindMemory(to: Float.self, capacity: count)
        #expect(Array(UnsafeBufferPointer(start: values, count: count)) == (1...count).map { $0 == 1 ? 1.5 : Float($0) })
    }

    /// glslang keeps per-thread state; compiles on several threads at once must not disturb each other.
    @Test func concurrentCompilesGiveTheSameMSL() async throws {
        let source = try shaderSource("convolution.comp")
        let sources = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<8 {
                group.addTask { try GLSLCompiler.compile(source, stage: .compute, entryPoint: "convolve").source }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        let expected = try GLSLCompiler.compile(source, stage: .compute, entryPoint: "convolve").source
        #expect(sources == Array(repeating: expected, count: 8))
    }

    @Test(arguments: [
        ("void main() { float x = ; }", GLSLStage.compute),
        // Shaders must not read files.
        ("#extension GL_GOOGLE_include_directive : require\n#include \"other.glsl\"\nvoid main() {}", .compute),
        // HOOKED_tex comes from the defines, which this call leaves out.
        ("layout(location = 0) out vec4 color; uniform sampler2D HOOKED_raw; void main() { color = HOOKED_tex(vec2(0)); }", .fragment),
    ])
    func invalidSourceThrowsTheCompilerLog(source: String, stage: GLSLStage) {
        #expect {
            try GLSLCompiler.compile(source, stage: stage, entryPoint: "invalid")
        } throws: { error in
            guard case .compile(let log) = error as? GLSLError else { return false }
            return log.contains("ERROR")
        }
    }

    @Test func sourceWithoutMainFailsToLink() {
        #expect {
            try GLSLCompiler.compile("layout(local_size_x = 1) in; void hook() {}", stage: .compute, entryPoint: "invalid")
        } throws: { error in
            guard case .link(let log) = error as? GLSLError else { return false }
            return log.contains("entry point")
        }
    }
}

/// Metal sees exactly the reflected bindings, with their texture types and access, and each block member at its
/// reflected offset (compiling may rename members, so offsets identify them).
func expectMetal(_ bindings: [any MTLBinding], toMatch shader: MSLShader) throws {
    let reflected = shader.textures.map { "texture \($0.textureIndex)" }
        + shader.textures.compactMap { $0.samplerIndex.map { "sampler \($0)" } }
        + shader.samplers.map { "sampler \($0.index)" }
        + shader.buffers.map { "buffer \($0.index)" }
    let metal = bindings.compactMap { binding -> String? in
        switch binding.type {
        case .texture: "texture \(binding.index)"
        case .sampler: "sampler \(binding.index)"
        case .buffer: "buffer \(binding.index)"
        default: nil
        }
    }
    #expect(Set(metal) == Set(reflected))

    for texture in shader.textures {
        let binding = try #require(bindings.first { $0.type == .texture && $0.index == texture.textureIndex } as? any MTLTextureBinding)
        #expect(binding.textureType == texture.textureType, "\(texture.name)")
        #expect(binding.access == texture.access, "\(texture.name)")
    }
    for buffer in shader.buffers {
        let binding = try #require(bindings.first { $0.type == .buffer && $0.index == buffer.index } as? any MTLBufferBinding)
        let members = try #require(binding.bufferStructType?.members, "\(buffer.name)")
        for member in buffer.members {
            let metal = try #require(members.first { $0.offset == member.offset }, "\(buffer.name).\(member.name)")
            if let array = member.array {
                #expect(metal.arrayType()?.stride == array.stride, "\(buffer.name).\(member.name)")
                // Metal reports a runtime-sized array as one element.
                #expect(metal.arrayType()?.arrayLength == max(array.length, 1), "\(buffer.name).\(member.name)")
            } else if let stride = member.matrixStride {
                // MSL pads the columns to the stride: a std140 `mat2` is `float2x4`.
                let reflected = try #require(floatMatrix(member.dataType), "\(buffer.name).\(member.name)")
                #expect(floatMatrix(metal.dataType)?.columns == reflected.columns, "\(buffer.name).\(member.name)")
                #expect(floatMatrix(metal.dataType)?.columnStride == stride, "\(buffer.name).\(member.name)")
                #expect(member.size == reflected.columns * stride, "\(buffer.name).\(member.name)")
            } else {
                #expect(metal.dataType == member.dataType, "\(buffer.name).\(member.name)")
            }
        }
    }
}

/// Columns of Metal's `floatCxR` and the bytes between them.
func floatMatrix(_ type: MTLDataType) -> (columns: Int, columnStride: Int)? {
    let matrices: [[MTLDataType]] = [
        [.float2x2, .float2x3, .float2x4],
        [.float3x2, .float3x3, .float3x4],
        [.float4x2, .float4x3, .float4x4],
    ]
    for (column, types) in matrices.enumerated() {
        if let row = types.firstIndex(of: type) {
            let rows = row + 2
            // A float3 column takes 16 bytes, as a float4 does.
            return (column + 2, rows == 3 ? 16 : rows * 4)
        }
    }
    return nil
}
