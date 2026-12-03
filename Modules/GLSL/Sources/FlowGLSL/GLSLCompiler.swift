import glslang
import spirv_cross

/// Compiles Vulkan GLSL (as mpv user shaders use it) to MSL: glslang to SPIR-V, then SPIRV-Cross to MSL.
///
/// Sources without `#version` compile as `#version 450`. Loose uniforms and unbound resources are allowed: uniforms
/// outside a block share one uniform block, `defaultUniformBlockName`. Thread-safe; each call compiles from scratch, so
/// cache the result.
public enum GLSLCompiler {
    /// The block holding loose uniforms, in `MSLShader.buffers`.
    public static let defaultUniformBlockName = "FlowUniforms"

    /// The versions of glslang and SPIRV-Cross, e.g. `glslang 16.0.0, SPIRV-Cross 0.65.0`: a translation cached by
    /// source holds only for these.
    public static let translatorVersion: String = {
        var glslang = glslang_version_t()
        glslang_get_version(&glslang)
        var major: UInt32 = 0, minor: UInt32 = 0, patch: UInt32 = 0
        spvc_get_version(&major, &minor, &patch)
        return "glslang \(glslang.major).\(glslang.minor).\(glslang.patch), SPIRV-Cross \(major).\(minor).\(patch)"
    }()

    /// The MSL of `source`'s `main` as function `entryPoint`, which must be a valid MSL name other than `main`.
    /// `defines` become `#define name value` lines before the source; a function-like macro puts its parameters in
    /// the name (`"HOOKED_tex(pos)"`).
    public static func compile(
        _ source: String,
        stage: GLSLStage,
        entryPoint: String,
        defines: [String: String] = [:]
    ) throws(GLSLError) -> MSLShader {
        let spirv = try SPIRVModule(glsl: source, stage: stage, defines: defines)
        return try spirv.translateToMSL(stage: stage, entryPoint: entryPoint)
    }
}

public enum GLSLStage: Sendable, Equatable {
    case fragment
    case compute
}

public enum GLSLError: Error, Equatable, CustomStringConvertible {
    /// glslang rejected the source while preprocessing or parsing; `log` has its `ERROR: 0:<line>:` messages.
    case compile(log: String)
    case link(log: String)
    /// SPIRV-Cross could not express the SPIR-V in MSL.
    case translate(message: String)

    public var description: String {
        switch self {
        case .compile(let log): "GLSL compile failed: \(log)"
        case .link(let log): "GLSL link failed: \(log)"
        case .translate(let message): "MSL translation failed: \(message)"
        }
    }
}
