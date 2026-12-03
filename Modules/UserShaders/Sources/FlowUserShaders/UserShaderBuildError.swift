import Foundation

/// Why a user shader is skipped or not imported (docs/architecture/modules.md#usershaders); English, for logs and the
/// shader list.
enum UserShaderBuildError: LocalizedError, Sendable, Equatable, CustomStringConvertible {
    case notImported(String)
    case unsupportedFlowVersion(Int)
    /// `//!TEXTURE` or `//!BUFFER`, which Flow does not bind yet.
    case unsupported(String)
    /// The per-frame constants exceed `Metal4NodePass.uniformLength`.
    case tooManyUniforms(Int)
    case compile(String)
    case noDevice

    var description: String {
        switch self {
        case .notImported(let name): "\(name) is not imported"
        case .unsupportedFlowVersion(let major): "//!FLOW \(major) is not supported"
        case .unsupported(let what): "\(what) is not supported"
        case .tooManyUniforms(let length): "\(length) bytes of uniforms do not fit"
        case .compile(let log): log
        case .noDevice: "no Metal 4 device"
        }
    }

    /// What the settings window shows when an import fails.
    var errorDescription: String? {
        description
    }
}
