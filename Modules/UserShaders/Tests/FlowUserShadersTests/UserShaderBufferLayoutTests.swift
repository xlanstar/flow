@testable import FlowUserShaders
import FlowGLSL
import Testing

/// `UserShaderBuffer.length`, the length a `//!BUFFER`'s data must have, against glslang's std140 and std430 layouts.
@Suite("User shader buffer layout")
struct UserShaderBufferLayoutTests {
    static let blocks: [[String]] = [
        ["float a"],
        ["vec3 a", "float b"],
        ["float a", "vec3 b"],
        ["float a[3]", "vec2 b"],
        ["vec3 a[2]", "float b"],
        ["vec2 a[3]", "float b"],
        ["mat2 a", "float b"],
        ["mat3 a", "vec2 b"],
        ["mat2x3 a", "mat3x2 b"],
        ["mat2 a[2]", "int b"],
        ["uint a", "vec4 b", "ivec2 c[3]", "uvec3 d"],
        ["mat4 a", "float b[2]"],
    ]

    @Test("The length matches the block glslang lays out", arguments: blocks, [false, true])
    func length(variables: [String], isStorage: Bool) throws {
        let text = "//!BUFFER B\n" + variables.map { "//!VAR \($0)\n" }.joined() + (isStorage ? "//!STORAGE\n" : "") + "\n//!HOOK MAIN\n"
        let buffer = try #require(UserShader(parsing: text, language: .glsl).buffers.first)
        // Reads every variable so the block is bound and reflected.
        let reads = buffer.variables.map { variable in
            let element = variable.arrayCount == nil ? variable.name : "\(variable.name)[0]"
            let scalar = variable.type.columns > 1 ? "\(element)[0][0]" : variable.type.rows > 1 ? "\(element).x" : element
            return "float(\(scalar))"
        }
        let qualifiers = isStorage ? "layout(std430) buffer" : "layout(std140) uniform"
        let glsl = """
        #version 450
        layout(local_size_x = 1) in;
        \(qualifiers) B {
        \(buffer.memberDeclarations.joined(separator: "\n"))
        };
        layout(std430) buffer Out { float sum; };
        void main() { sum = \(reads.joined(separator: " + ")); }
        """
        let shader = try GLSLCompiler.compile(glsl, stage: .compute, entryPoint: "layout_test")
        let reflected = try #require(shader.buffers.first { $0.name == "B" })
        #expect(buffer.length == reflected.size)
    }
}
