@testable import FlowUserShaders
import Foundation
import Metal
import Testing

/// The compiler's cache by source hash: translated MSL and an `MTL4Archive` per shader
/// (docs/architecture/modules.md#usershaders).
@Suite("User shader compiler")
struct UserShaderCompilerTests {
    static let source = """
    //!HOOK MAIN
    //!BIND HOOKED
    vec4 hook() { return HOOKED_tex(HOOKED_pos).bgra; }
    """

    @Test("A second compiler finds the translation and the archive the first left", .requiresMetal4)
    func cachesBySource() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "FlowUserShaderCache-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try ShaderRunner(cacheDirectory: directory)
        let nodes = try await first.nodes(Self.source)
        #expect(nodes.count == 1)
        let program = try #require(nodes.first?.program)
        let archive = UserShaderCompiler.key(UserShaderCompiler.key(program.source)) + ".mtl4archive"
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(files.filter { $0.hasSuffix(".json") }.count == 1)
        // Under shader validation (scripts/test.sh) the capture lands in the serializer 7–11 ms after the synchronous
        // compile returns, so the first run may write no archive: 13 of 150 full-suite runs, none of 100 without
        // validation.
        withKnownIssue("Shader validation captures after the compile returns", isIntermittent: true) {
            #expect(files.contains(archive))
        } when: {
            ProcessInfo.processInfo.environment["MTL_SHADER_VALIDATION"] == "1"
        }

        let second = try ShaderRunner(cacheDirectory: directory)
        let shader = try UserShader(parsing: Self.source, language: .glsl)
        let context = UserShaderPassContext(shader: shader, pass: shader.passes[0], stage: "MAIN", parameterValues: [:])
        #expect(try second.compiler.program(context) == first.compiler.program(context))
        let image = try await second.run(#require(second.nodes(Self.source).first), input: second.texture(width: 2, height: 2) { _, _ in SIMD4(1, 0, 0.5, 1) })
        #expect(image.pixels.allSatisfy { isClose($0, SIMD4(0.5, 0, 1, 1)) })
        // The same source keys the same files; only an archive the first run missed is new.
        let after = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(Set(after).subtracting([archive]) == Set(files).subtracting([archive]))
    }

    @Test("An archive serves the passes it holds and misses others", .requiresMetal4)
    func archiveLookup() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "FlowUserShaderCache-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runner = try ShaderRunner(cacheDirectory: directory)
        let program = try await #require(runner.nodes(Self.source).first?.program)
        let other = try await #require(runner.nodes(Self.source.replacingOccurrences(of: ".bgra", with: ".rgba")).first?.program)
        let compiler = runner.compiler
        let url = directory.appending(path: UserShaderCompiler.key(UserShaderCompiler.key(program.source)) + ".mtl4archive")
        guard let archive = try? compiler.device.makeArchive(url: url) else {
            // Under shader validation (scripts/test.sh) the archive is one this OS rejects: compiling again still works.
            #expect(try ShaderRunner(cacheDirectory: directory).compiler.pipelineStates([program]).count == 1)
            return
        }
        let metal = try compiler.device.makeCompiler(descriptor: MTL4CompilerDescriptor())
        #expect(throws: Never.self) {
            try compiler.compile([program], keys: ["hit"], compiler: metal, archive: archive, cached: false)
        }
        #expect(throws: UserShaderBuildError.self) {
            try compiler.compile([other], keys: ["miss"], compiler: metal, archive: archive, cached: false)
        }
    }

    /// Another instance of the same source reuses its pipeline states; the cache keeps none the nodes let go.
    @Test("Memory holds a pipeline state only while a node does", .requiresMetal4)
    func statesFollowTheirNodes() async throws {
        let runner = try ShaderRunner()
        let program = try await #require(runner.nodes(Self.source).first?.program)
        var states: [any MTLComputePipelineState]? = try runner.compiler.pipelineStates([program])
        weak let released = states?.first
        #expect(try runner.compiler.pipelineStates([program]).first === released)
        states = nil
        #expect(released == nil)
    }

    @Test("The translation cache leaves the dispatch to the pass: block sizes are not cached", .requiresMetal4)
    func blockSizeNotCached() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "FlowUserShaderCache-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runner = try ShaderRunner(cacheDirectory: directory)
        func compute(_ block: Int) async throws -> UserShaderProgram.Compute? {
            try await runner.nodes("""
            //!HOOK MAIN
            //!BIND HOOKED
            //!COMPUTE \(block) 8 8 8
            void hook() { imageStore(out_image, ivec2(gl_GlobalInvocationID), HOOKED_tex(HOOKED_pos)); }
            """).first?.program.compute
        }
        #expect(try await compute(8)?.blockWidth == 8)
        #expect(try await compute(16)?.blockWidth == 16)
    }

    @Test("Keys differ by source")
    func keys() {
        #expect(UserShaderCompiler.key("a") != UserShaderCompiler.key("b"))
        #expect(UserShaderCompiler.key("a").count == 64)
    }
}
