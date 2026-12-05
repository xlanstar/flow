import CommonCrypto
import FlowGLSL
import FlowMetal
import Foundation
import Metal
import Synchronization

/// Turns passes into pipeline states off the main actor and the Render thread (docs/architecture/modules.md#usershaders):
/// `.glsl` through FlowGLSL to MSL, both languages with `MTL4Compiler` off the cooperative pool (`Metal4Compile`).
/// Caches under `cacheDirectory` by a hash of the source: the MSL and bindings translated from GLSL (with the
/// translator's version), and one `MTL4Archive` per shader; the current build's pipeline states in memory too, so
/// reordering reuses them.
final class UserShaderCompiler: Sendable {
    let device: any MTLDevice
    /// `nil` caches in memory only.
    let cacheDirectory: URL?
    private let compiler: any MTL4Compiler
    private let abi: String
    private let states = Mutex<[String: any MTLComputePipelineState]>([:])

    /// Bumped when what the cache holds changes meaning.
    private static let cacheVersion = "1"

    init(device: any MTLDevice, cacheDirectory: URL?) throws(UserShaderBuildError) {
        guard device.supportsFamily(.metal4), let compiler = try? device.makeCompiler(descriptor: MTL4CompilerDescriptor()),
              let abi = Metal4ShaderABI.header() else { throw .noDevice }
        self.device = device
        self.cacheDirectory = cacheDirectory
        self.compiler = compiler
        self.abi = abi
    }

    /// `~/Library/Caches/dev.lanstar.flow/UserShaders/`: derived from the imported files, so purgeable.
    static var defaultCacheDirectory: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appending(path: "dev.lanstar.flow/UserShaders", directoryHint: .isDirectory)
    }

    /// The pass at `context`'s hook as MSL and bindings.
    func program(_ context: UserShaderPassContext) throws(UserShaderBuildError) -> UserShaderProgram {
        let program: UserShaderProgram = switch context.shader.language {
        case .metal:
            try MSLPassSource.program(context, abi: abi, device: device)
        case .glsl:
            try glslProgram(context)
        }
        guard program.layout.length <= Metal4NodePass.uniformLength else { throw .tooManyUniforms(program.layout.length) }
        return program
    }

    /// Pipeline states of `programs`, one shader's passes: from memory, else from the archive of an earlier run, else
    /// compiled and archived; an archive that misses (after an OS or driver update) is written again.
    func pipelineStates(_ programs: [UserShaderProgram]) async throws(UserShaderBuildError) -> [any MTLComputePipelineState] {
        let keys = programs.map { Self.key($0.source) }
        let cached = states.withLock { states in keys.compactMap { states[$0] } }
        if cached.count == keys.count { return cached }
        let archiveURL = cacheDirectory?.appending(path: Self.key(keys.joined()) + ".mtl4archive")
        if let archiveURL, let archive = try? device.makeArchive(url: archiveURL),
           let archived = try? await compile(programs, keys: keys, compiler: compiler, archive: archive) {
            return archived
        }
        guard let archiveURL, let serializer = makeSerializer(), let capturing = makeCompiler(capturingInto: serializer) else {
            return try await compile(programs, keys: keys, compiler: compiler, archive: nil)
        }
        let made = try await compile(programs, keys: keys, compiler: capturing, archive: nil, cached: false)
        if makeCacheDirectory() {
            // Under shader validation the capture lands in the serializer about 10 ms after the synchronous compile
            // returns, with no call to wait for it; the archive then misses the pipeline and the next run compiles and
            // writes it again.
            try? serializer.serializeAsArchiveAndFlush(url: archiveURL)
        }
        return made
    }

    /// Drops the pipeline states of passes no longer in `programs`, the current build's: other values of a `CONSTANT`
    /// or `DEFINE` parameter compile again.
    func keepStates(of programs: [UserShaderProgram]) {
        let keys = Set(programs.map { Self.key($0.source) })
        states.withLock { $0 = $0.filter { keys.contains($0.key) } }
    }

    /// `programs`' states with `compiler`, those in memory reused unless `cached` is false (a serializer captures only
    /// what it compiles); from `archive` only, which throws on a miss.
    func compile(
        _ programs: [UserShaderProgram],
        keys: [String],
        compiler: any MTL4Compiler,
        archive: (any MTL4Archive)?,
        cached: Bool = true
    ) async throws(UserShaderBuildError) -> [any MTLComputePipelineState] {
        var made: [any MTLComputePipelineState] = []
        for (program, key) in zip(programs, keys) {
            if cached, let state = states.withLock({ $0[key] }) {
                made.append(state)
                continue
            }
            let state = try await Metal4Compile.run { () throws(UserShaderBuildError) -> any MTLComputePipelineState in
                do {
                    let library = MTL4LibraryDescriptor()
                    library.source = program.source
                    let function = MTL4LibraryFunctionDescriptor()
                    function.name = program.entryPoint
                    function.library = try compiler.makeLibrary(descriptor: library)
                    let descriptor = MTL4ComputePipelineDescriptor()
                    descriptor.computeFunctionDescriptor = function
                    if let archive {
                        return try archive.makeComputePipelineState(descriptor: descriptor)
                    }
                    return try compiler.makeComputePipelineState(descriptor: descriptor)
                } catch {
                    throw .compile(error.localizedDescription)
                }
            }
            states.withLock { $0[key] = state }
            made.append(state)
        }
        return made
    }

    private func makeSerializer() -> (any MTL4PipelineDataSetSerializer)? {
        let descriptor = MTL4PipelineDataSetSerializerDescriptor()
        descriptor.configuration = .captureBinaries
        return device.makePipelineDataSetSerializer(descriptor: descriptor)
    }

    private func makeCompiler(capturingInto serializer: any MTL4PipelineDataSetSerializer) -> (any MTL4Compiler)? {
        let descriptor = MTL4CompilerDescriptor()
        descriptor.pipelineDataSetSerializer = serializer
        return try? device.makeCompiler(descriptor: descriptor)
    }

    /// What translating a pass's GLSL gives, cached by the GLSL and the translator's version; the uniform layout and
    /// dispatch come from the pass, so they are not cached.
    private struct Translation: Codable {
        let source: String
        let entryPoint: String
        let uniformBuffer: Int?
        let textures: [UserShaderProgram.Texture?]
        let buffers: [Int?]
        let output: Int
    }

    private func glslProgram(_ context: UserShaderPassContext) throws(UserShaderBuildError) -> UserShaderProgram {
        let glsl = try GLSLPassSource.source(context)
        let url = cacheDirectory?.appending(path: Self.key("\(GLSLCompiler.translatorVersion)/\(glsl)") + ".json")
        var translation = url.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(Translation.self, from: $0) }
        if translation == nil {
            let made = try translate(glsl, context: context)
            if let url, makeCacheDirectory(), let data = try? JSONEncoder().encode(made) {
                try? data.write(to: url, options: .atomic)
            }
            translation = made
        }
        guard let translation else { throw .compile("No translation") }
        return UserShaderProgram(
            source: translation.source,
            entryPoint: translation.entryPoint,
            uniformBuffer: translation.uniformBuffer,
            textures: translation.textures,
            buffers: translation.buffers,
            output: translation.output,
            layout: context.layout,
            compute: context.compute
        )
    }

    private func translate(_ glsl: String, context: UserShaderPassContext) throws(UserShaderBuildError) -> Translation {
        let shader: MSLShader
        do {
            shader = try GLSLCompiler.compile(glsl, stage: .compute, entryPoint: UserShaderProgram.entryPoint)
        } catch {
            throw .compile(error.description)
        }
        guard let output = shader.textures.first(where: { $0.name == UserShaderGLSL.Identifier.outputImage }) else {
            throw .compile("The pass writes no output")
        }
        let bindings = context.bindings
        let textures = bindings.indices.map { index in shader.textures.first { $0.name == UserShaderGLSL.Identifier.texture(index) } }
        for (binding, texture) in zip(bindings, textures) {
            guard case .userTexture(let name) = binding, texture?.access == .readWrite,
                  let declared = context.shader.textures.first(where: { $0.name == name }),
                  !UserShaderResources.canReadAndWrite(declared.format, device: device)
            else { continue }
            throw .unsupported("//!TEXTURE \(name) in \(declared.format.glslImageFormat ?? "its format"), loaded and stored in one pass,")
        }
        return Translation(
            source: shader.source,
            entryPoint: shader.entryPoint,
            uniformBuffer: shader.buffers.first { $0.name == "FlowPassUniforms" }?.index,
            textures: textures.map { $0.map { UserShaderProgram.Texture(texture: $0.textureIndex, sampler: $0.samplerIndex) } },
            buffers: bindings.indices.map { index in shader.buffers.first { $0.name == GLSLPassSource.bufferBlock(index) }?.index },
            output: output.textureIndex
        )
    }

    private func makeCacheDirectory() -> Bool {
        guard let cacheDirectory else { return false }
        return (try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)) != nil
    }

    /// SHA-256 of `source` with the cache's version and the Shader ABI's, hexadecimal.
    static func key(_ source: String) -> String {
        // CommonCrypto is in libSystem; CryptoKit would add a framework to the app's launch.
        let data = Array("\(cacheVersion)/\(Metal4ShaderABI.major)/\(source)".utf8)
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        CC_SHA256(data, CC_LONG(data.count), &digest)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
