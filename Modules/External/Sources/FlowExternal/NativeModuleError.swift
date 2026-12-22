import FlowModuleABI

/// Why loading a module or calling it failed.
package enum NativeModuleError: Error, Sendable, Equatable, CustomStringConvertible {
    /// Made with `init()`, which has no bundle to load.
    case noBundle
    /// The manifest's `abi` is a major Flow has no adapter for.
    case unsupportedABI(Int)
    /// The manifest's `requires` names capabilities Flow lacks.
    case missingCapabilities([String])
    /// `dlopen` failed, with its message.
    case unloadable(String)
    /// The binary exports none of the entry points Flow supports, e.g. `flow_module_v0`.
    case noEntryPoint([String])
    /// A function the ABI requires is NULL.
    case missingFunction(String)
    /// A module function returned `code` other than FLOW_OK, with the message it set.
    case failed(code: Int32, message: String)
    /// The module returned a value outside the ABI.
    case invalid(String)
    /// A component needs a capability or runtime that Flow and the module do not share (FLOW_ERROR_INCOMPATIBLE).
    case incompatible(String)
    /// A display node's `prepare` failed once, with this reason: the node is left out from then on.
    case prepareFailed(String)
    /// The module was retired (uninstalled or upgraded) in this process, so its binary is not activated again.
    case retired

    package var description: String {
        switch self {
        case .noBundle: "no bundle"
        case .unsupportedABI(let major): "ABI \(major) is not supported"
        case .missingCapabilities(let capabilities): "Flow lacks \(capabilities.joined(separator: ", "))"
        case .unloadable(let message): message
        case .noEntryPoint(let symbols): "exports none of \(symbols.joined(separator: ", "))"
        case .missingFunction(let name): "\(name) is NULL"
        case .failed(let code, let message): message.isEmpty ? "error \(Self.name(of: code))" : "\(message) (\(Self.name(of: code)))"
        case .invalid(let reason), .incompatible(let reason): reason
        case .prepareFailed(let reason): "prepare failed: \(reason)"
        case .retired: "retired until Flow restarts"
        }
    }

    /// FLOW_ERROR_*'s name in lowercase, as the SDKs print it, e.g. `incompatible`; else the number.
    static func name(of code: Int32) -> String {
        switch code {
        case FLOW_ERROR_FAILED: "failed"
        case FLOW_ERROR_RESET_REQUIRED: "reset_required"
        case FLOW_ERROR_DUPLICATE: "duplicate"
        case FLOW_ERROR_REVOKED: "revoked"
        case FLOW_ERROR_INCOMPATIBLE: "incompatible"
        default: "\(code)"
        }
    }
}
