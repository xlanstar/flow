import Foundation

/// Why an `HTTPSource` failed. The description is English, for logs; `errorDescription` is the system's wording in the
/// app's language, which the error alert shows (docs/architecture/player-api.md#errors).
enum HTTPSourceError: LocalizedError, Sendable, Equatable, CustomStringConvertible {
    /// URLSession failed: no connection, host not found, TLS, a timeout.
    case transport(URLError)
    /// The server answered another status than 200 or 206.
    case status(Int)
    /// A 206 response starting elsewhere than the request asked.
    case unexpectedRange(requested: Int64, start: Int64)
    /// The body ended before the length the server gave.
    case truncated(at: Int64)
    /// URLSession delivered more chunks than the stream holds before the reader took them.
    case overflow
    case cancelled

    init(_ error: any Error) {
        if let error = error as? URLError {
            self = error.code == .cancelled ? .cancelled : .transport(error)
        } else {
            self = .transport(URLError(.unknown))
        }
    }

    var description: String {
        switch self {
        case .transport(let error): "URLError \(error.code.rawValue)"
        case .status(let code): "HTTP \(code)"
        case .unexpectedRange(let requested, let start): "asked for bytes from \(requested), got from \(start)"
        case .truncated(let offset): "body ended at \(offset)"
        case .overflow: "too many chunks waiting"
        case .cancelled: "cancelled"
        }
    }

    var errorDescription: String? {
        switch self {
        case .transport(let error):
            return error.localizedDescription
        case .status(let code):
            let reason = HTTPURLResponse.localizedString(forStatusCode: code)
            return "\(reason.prefix(1).uppercased())\(reason.dropFirst()) (HTTP \(code))"
        case .unexpectedRange, .truncated, .overflow, .cancelled:
            return nil
        }
    }

    /// The connection closed in the middle of the response.
    var isDroppedConnection: Bool {
        if case .transport(let error) = self { error.code == .networkConnectionLost } else { false }
    }

    /// A later request may succeed: the connection dropped or timed out, or the server is busy.
    var isTransient: Bool {
        switch self {
        case .transport(let error):
            [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .dnsLookupFailed, .resourceUnavailable]
                .contains(error.code)
        case .status(let code): [408, 429, 500, 502, 503, 504].contains(code)
        case .truncated, .overflow: true
        case .unexpectedRange, .cancelled: false
        }
    }
}
