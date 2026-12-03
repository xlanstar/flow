@testable import FlowUserShaders
import FlowMetal
import FlowPlayerAPI
import Testing

/// What leaves a shader out, and the reason it gives (docs/architecture/modules.md#usershaders).
@Suite("User shader failures", .requiresMetal4)
struct UserShaderFailureTests {
    let runner: ShaderRunner

    init() throws {
        runner = try ShaderRunner()
    }

    func failure(_ text: String, _ language: UserShaderLanguage = .glsl) async -> UserShaderBuildError? {
        do {
            _ = try await runner.nodes(text, language)
            return nil
        } catch let error as UserShaderBuildError {
            return error
        } catch {
            Issue.record("\(error)")
            return nil
        }
    }

    @Test("A GLSL error names the line in the file")
    func glslError() async throws {
        let error = try await #require(failure("""
        //!HOOK MAIN
        //!BIND HOOKED
        vec4 hook() {
            return undefined_name;
        }
        """))
        guard case .compile(let log) = error else {
            Issue.record("\(error)")
            return
        }
        #expect(log.contains("4:"), "\(log)")
        #expect(log.contains("undefined_name"))
    }

    @Test("An MSL error fails the shader")
    func mslError() async throws {
        let error = try await #require(failure("""
        //!FLOW \(Metal4ShaderABI.major)
        //!HOOK MAIN
        vec4 hook() { return not_declared; }
        """, .metal))
        guard case .compile(let log) = error else {
            Issue.record("\(error)")
            return
        }
        #expect(log.contains("not_declared"), "\(log)")
    }

    @Test("A .metal shader for another Shader ABI major")
    func flowVersion() async {
        #expect(await failure("//!FLOW 99\n//!HOOK MAIN\nvec4 hook() { return vec4(1.0); }", .metal) == .unsupportedFlowVersion(99))
    }

    @Test("Storage textures, buffers, and textures in .metal are not bound yet")
    func unsupportedBlocks() async {
        let storage = await failure("""
        //!TEXTURE STATE
        //!SIZE 2 2
        //!FORMAT r32f
        //!STORAGE

        //!HOOK MAIN
        //!BIND STATE
        vec4 hook() { return vec4(1.0); }
        """)
        #expect(storage == .unsupported("//!TEXTURE STATE with //!STORAGE"))
        let buffer = await failure("""
        //!BUFFER WEIGHTS
        //!VAR float weight
        0000803f
        //!HOOK MAIN
        //!BIND WEIGHTS
        vec4 hook() { return vec4(weight); }
        """)
        #expect(buffer == .unsupported("//!BUFFER WEIGHTS"))
        let metal = await failure("""
        //!FLOW \(Metal4ShaderABI.major)
        //!TEXTURE LUT
        //!SIZE 2
        //!FORMAT r8
        0000
        //!HOOK MAIN
        //!BIND LUT
        vec4 hook() { return vec4(1.0); }
        """, .metal)
        #expect(metal == .unsupported("//!TEXTURE LUT"))
    }

    @Test("Uniforms past what one pass's region holds")
    func tooManyUniforms() async {
        let parameters = (0..<60).map { "//!PARAM p\($0)\n//!TYPE float\n1.0\n" }.joined()
        let error = await failure(parameters + "//!HOOK MAIN\nvec4 hook() { return vec4(p0); }")
        guard case .tooManyUniforms = error else {
            Issue.record("\(String(describing: error))")
            return
        }
    }
}
