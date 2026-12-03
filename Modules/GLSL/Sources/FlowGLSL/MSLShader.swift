public import Metal

/// GLSL translated to MSL, with the bindings the caller sets to run it.
///
/// Indices are those of the MSL entry point's `[[texture(n)]]`, `[[sampler(n)]]`, and `[[buffer(n)]]` attributes,
/// numbered from 0 per kind by SPIRV-Cross, not in declaration order. Resources the entry point does not use have none
/// and are left out.
public struct MSLShader: Sendable {
    /// MSL source with one entry point, `entryPoint`.
    public let source: String
    public let entryPoint: String
    public let textures: [Texture]
    /// Samplers declared apart from their textures (`sampler`); a `sampler2D` reports its sampler in `textures`.
    public let samplers: [Sampler]
    /// Uniform blocks, storage blocks, and push constants. Loose uniforms (`uniform float x;`) share one uniform block,
    /// `GLSLCompiler.defaultUniformBlockName`.
    public let buffers: [Buffer]
    /// `local_size_x/y/z` of a compute shader; `nil` for a fragment shader.
    public let threadsPerThreadgroup: MTLSize?

    public struct Texture: Sendable, Equatable {
        /// The GLSL variable name.
        public let name: String
        public let textureType: MTLTextureType
        public let textureIndex: Int
        /// Set for a combined image sampler (`sampler2D`).
        public let samplerIndex: Int?
        /// `.readOnly` for sampled textures; storage images (`image2D`) follow `readonly` or `writeonly`, else whether
        /// the shader reads or writes them.
        public let access: MTLBindingAccess
    }

    public struct Sampler: Sendable, Equatable {
        public let name: String
        public let index: Int
    }

    public enum BufferKind: Sendable, Equatable {
        case uniform
        case storage
        case pushConstant
    }

    public struct Buffer: Sendable, Equatable {
        /// The GLSL block name (`uniform Params { … }` is `Params`).
        public let name: String
        public let kind: BufferKind
        public let index: Int
        /// Bytes up to the end of the last member; a runtime-sized array adds its elements beyond this.
        public let size: Int
        public let members: [Member]
    }

    /// One block member at its byte offset in the block's GLSL layout.
    public struct Member: Sendable, Equatable {
        public let name: String
        public let offset: Int
        public let size: Int
        /// The element type: `.float3`, `.float4x4`, `.struct`, and so on; `.none` for types Metal has no name for.
        public let dataType: MTLDataType
        /// Set for a matrix: the bytes between its columns. MSL pads the columns to match, so a std140 `mat2` is
        /// `.float2x2` here but `float2x4` in the MSL.
        public let matrixStride: Int?
        /// Set for an array: its outermost length, 0 when runtime-sized, and the bytes between its elements.
        public let array: ArrayLayout?
    }

    public struct ArrayLayout: Sendable, Equatable {
        public let length: Int
        public let stride: Int
    }
}
