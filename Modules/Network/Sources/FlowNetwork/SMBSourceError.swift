import Foundation

/// Why an `SMBSource` failed. The description is English, for logs; `errorDescription` is the system's wording of the
/// POSIX error, which the error alert shows (docs/architecture/player-api.md#errors).
enum SMBSourceError: LocalizedError, Sendable, Equatable, CustomStringConvertible {
    /// Not `smb://host/share/path`.
    case invalidURL
    /// The host, the connection, or the server failed: the POSIX error libsmb2 maps the server's status to (`EAUTH` for
    /// a wrong user or password), and its message.
    case failed(POSIXErrorCode, String)
    case cancelled

    var code: POSIXErrorCode? {
        if case .failed(let code, _) = self { code } else { nil }
    }

    var description: String {
        switch self {
        case .invalidURL: "not an smb://host/share/path URL"
        case .failed(let code, let message): "\(message) (errno \(code.rawValue))"
        case .cancelled: "cancelled"
        }
    }

    var errorDescription: String? {
        code.flatMap { (POSIXError($0) as NSError).localizedFailureReason }
    }

    /// A new connection may succeed: this one broke or went silent, or the server was unreachable or refused it (a
    /// network change, a restarting server). Only reconnects retry; `connect()` fails at once.
    var isTransient: Bool {
        guard let code else { return false }
        return [
            .ECONNRESET, .ECONNABORTED, .EPIPE, .ENOTCONN, .ETIMEDOUT, .ENETDOWN, .ENETUNREACH, .ENETRESET, .EHOSTDOWN,
            .EHOSTUNREACH, .ECONNREFUSED,
        ].contains(code)
    }
}
