public import Foundation

/// Why a shader file was rejected, at a 1-based line.
public struct UserShaderParseError: LocalizedError, Sendable, Equatable, CustomStringConvertible {
    public enum Reason: Sendable, Equatable {
        /// No `//!` line at all.
        case noDirectives
        /// A `.metal` shader whose first directive is not `//!FLOW <major>`.
        case missingFlowVersion
        case invalidFlowVersion(String)
        case unknownDirective(String)
        /// Not a GLSL identifier, so it could not be named in the shader.
        case invalidName(directive: String, name: String)
        /// A second `//!TEXTURE`, `//!BUFFER`, `//!PARAM`, or `ENUM` choice of this name.
        case duplicateName(String)
        /// More `//!HOOK` or `//!BIND` lines in one pass than libplacebo allows.
        case tooMany(directive: String, limit: Int)
        case invalidArgument(directive: String, argument: String)
        case invalidExpression(directive: String, UserShaderExpressionError)
        case unknownFormat(String)
        case missingFormat
        /// `//!FILTER LINEAR` on an integer format.
        case unfilterableFormat(String)
        /// A `//!TEXTURE` or `//!BUFFER` body that is not hexadecimal bytes.
        case invalidData
        case dataSizeMismatch(expected: Int, actual: Int)
        case missingParameterType
        /// A `//!PARAM` value, minimum, or maximum that is not a number of its type.
        case invalidValue(String)
        case emptyChoices
        case invalidRange(minimum: Double, maximum: Double)
        case valueOutOfRange(value: Double, minimum: Double, maximum: Double)
    }

    public var line: Int
    public var reason: Reason

    public init(line: Int, reason: Reason) {
        self.line = line
        self.reason = reason
    }

    public var description: String {
        "line \(line): \(reason)"
    }

    /// What the settings window shows when an import fails.
    public var errorDescription: String? {
        description
    }
}

extension UserShaderParseError.Reason: CustomStringConvertible {
    public var description: String {
        switch self {
        case .noDirectives: "no //! directive"
        case .missingFlowVersion: "the first directive of a .metal shader must be //!FLOW <major>"
        case .invalidFlowVersion(let version): "invalid //!FLOW version '\(version)'"
        case .unknownDirective(let name): "unknown directive //!\(name)"
        case .invalidName(let directive, let name): "//!\(directive): '\(name)' is not an identifier"
        case .duplicateName(let name): "'\(name)' is declared twice"
        case .tooMany(let directive, let limit): "more than \(limit) //!\(directive) in one pass"
        case .invalidArgument(let directive, let argument): "//!\(directive): invalid argument '\(argument)'"
        case .invalidExpression(let directive, let error): "//!\(directive): \(error)"
        case .unknownFormat(let name): "unknown //!FORMAT '\(name)'"
        case .missingFormat: "//!TEXTURE without //!FORMAT"
        case .unfilterableFormat(let name): "//!FILTER LINEAR on integer format '\(name)'"
        case .invalidData: "the body is not hexadecimal bytes"
        case .dataSizeMismatch(let expected, let actual): "\(actual) bytes of data, expected \(expected)"
        case .missingParameterType: "//!PARAM without //!TYPE"
        case .invalidValue(let value): "'\(value)' is not a value of the parameter's type"
        case .emptyChoices: "//!TYPE ENUM without choices"
        case .invalidRange(let minimum, let maximum): "//!MINIMUM \(minimum) is above //!MAXIMUM \(maximum)"
        case .valueOutOfRange(let value, let minimum, let maximum): "default \(value) is outside \(minimum)...\(maximum)"
        }
    }
}
