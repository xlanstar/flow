@testable import FlowUserShaders
import FlowMetal
import FlowPlayerAPI
import Foundation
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

    @Test("BUFFER in .metal, which has no MSL layout yet")
    func metalBuffer() async {
        let error = await failure("""
        //!FLOW \(Metal4ShaderABI.major)
        //!BUFFER WEIGHTS
        //!VAR float weight
        0000803f
        //!HOOK MAIN
        //!BIND WEIGHTS
        vec4 hook() { return vec4(1.0); }
        """, .metal)
        #expect(error == .unsupported("//!BUFFER WEIGHTS in .metal"))
    }

    @Test("BUFFER data must fill its block's layout: std140 pads the array to 16-byte elements")
    func bufferDataSize() async {
        let error = await failure("""
        //!BUFFER WEIGHTS
        //!VAR float weights[2]
        0000803f0000803f
        //!HOOK MAIN
        //!BIND WEIGHTS
        vec4 hook() { return vec4(weights[0]); }
        """)
        #expect(error == .bufferDataSize("WEIGHTS", expected: 32, actual: 8))
        #expect(error?.description == "//!BUFFER WEIGHTS has 8 bytes of data, not the 32 of its layout")
    }

    @Test("A storage TEXTURE needs a format passes can store to, and load and store in one pass")
    func storageFormats() async {
        let rgb = await failure("""
        //!TEXTURE STATE
        //!SIZE 2 2
        //!FORMAT rgb8
        //!STORAGE

        //!HOOK MAIN
        vec4 hook() { return vec4(1.0); }
        """)
        #expect(rgb == .unsupported("//!TEXTURE STATE with 3 components and //!STORAGE"))
        let loadedAndStored = """
        //!TEXTURE STATE
        //!SIZE 2 2
        //!FORMAT rg16
        //!STORAGE

        //!HOOK MAIN
        //!BIND STATE
        vec4 hook() {
            imageStore(STATE, ivec2(0), imageLoad(STATE, ivec2(1)));
            return vec4(1.0);
        }
        """
        #expect(await failure(loadedAndStored) == .unsupported("//!TEXTURE STATE in rg16, loaded and stored in one pass,"))
        let stored = loadedAndStored.replacingOccurrences(of: "imageLoad(STATE, ivec2(1))", with: "vec4(0.5)")
        #expect(await failure(stored) == nil, "storing alone takes any format")
        let metal = await failure("""
        //!FLOW \(Metal4ShaderABI.major)
        //!TEXTURE STATE
        //!SIZE 2 2
        //!FORMAT rg16
        //!STORAGE

        //!HOOK MAIN
        //!BIND STATE
        vec4 hook() { return vec4(1.0); }
        """, .metal)
        #expect(metal == .unsupported("//!TEXTURE STATE in rg16 with //!STORAGE in .metal"))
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
