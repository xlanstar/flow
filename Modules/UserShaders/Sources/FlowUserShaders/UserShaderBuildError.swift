import Foundation

/// Why a user shader is skipped or not imported (docs/architecture/modules.md#usershaders); English, for logs and the
/// shader list.
enum UserShaderBuildError: LocalizedError, Sendable, Equatable, CustomStringConvertible {
    case notImported(String)
    case unsupportedFlowVersion(Int)
    /// What Flow cannot run, such as a `//!BUFFER` in `.metal`.
    case unsupported(String)
    /// A `//!BUFFER`'s data is not empty and not the length of its block's layout (std140 or std430).
    case bufferDataSize(String, expected: Int, actual: Int)
    /// The per-frame constants exceed `Metal4NodePass.uniformLength`.
    case tooManyUniforms(Int)
    case compile(String)
    case noDevice
    /// The file does not parse, or its `//!PARAM`s are not node parameters, e.g. one named `type`.
    case unusable(String)

    var description: String {
        switch self {
        case .notImported(let name): "\(name) is not imported"
        case .unsupportedFlowVersion(let major): "//!FLOW \(major) is not supported"
        case .unsupported(let what): "\(what) is not supported"
        case .bufferDataSize(let name, let expected, let actual):
            "//!BUFFER \(name) has \(actual) bytes of data, not the \(expected) of its layout"
        case .tooManyUniforms(let length): "\(length) bytes of uniforms do not fit"
        case .compile(let log): log
        case .noDevice: "no Metal 4 device"
        case .unusable(let reason): reason
        }
    }

    /// What the settings window shows when an import fails.
    var errorDescription: String? {
        description
    }
}
