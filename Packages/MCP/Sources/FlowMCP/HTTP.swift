import Foundation

/// Just enough HTTP/1.1 for one request per loopback connection.
struct HTTPRequest {
    var method: String
    var path: String
    /// Lowercased names.
    var headers: [String: String]
    var body: Data

    enum Parse {
        case incomplete
        case complete(HTTPRequest)
        case failed(HTTPStatus)
    }

    static let maxHeaderBytes = 16 * 1024
    static let maxBodyBytes = 1 << 20

    static func parse(_ buffer: Data) -> Parse {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            return buffer.count > maxHeaderBytes ? .failed(.contentTooLarge) : .incomplete
        }
        // Foundation splitting keeps generic specializations out of the binary.
        let lines = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let requestLine = lines[0].components(separatedBy: " ")
        guard requestLine.count == 3, requestLine[2].hasPrefix("HTTP/1.") else { return .failed(.badRequest) }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return .failed(.badRequest) }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        // MCP clients send a Content-Length; chunked bodies are not worth supporting.
        guard headers["transfer-encoding"] == nil else { return .failed(.lengthRequired) }
        guard let length = Int(headers["content-length"] ?? "0"), length >= 0 else { return .failed(.badRequest) }
        guard length <= maxBodyBytes else { return .failed(.contentTooLarge) }
        let body = buffer[end.upperBound...]
        guard body.count >= length else { return .incomplete }
        let path = requestLine[1].components(separatedBy: "?")[0]
        return .complete(HTTPRequest(method: requestLine[0], path: path, headers: headers, body: Data(body.prefix(length))))
    }
}

enum HTTPStatus: Int {
    case ok = 200
    case accepted = 202
    case badRequest = 400
    case forbidden = 403
    case notFound = 404
    case methodNotAllowed = 405
    case lengthRequired = 411
    case contentTooLarge = 413

    var reason: String {
        switch self {
        case .ok: "OK"
        case .accepted: "Accepted"
        case .badRequest: "Bad Request"
        case .forbidden: "Forbidden"
        case .notFound: "Not Found"
        case .methodNotAllowed: "Method Not Allowed"
        case .lengthRequired: "Length Required"
        case .contentTooLarge: "Content Too Large"
        }
    }
}

struct HTTPResponse {
    var status: HTTPStatus
    /// At most one extra header: every response here needs none or one.
    var header: (name: String, value: String)?
    var body = Data()

    init(status: HTTPStatus, header: (name: String, value: String)? = nil, body: Data = Data()) {
        self.status = status
        self.header = header
        self.body = body
    }

    /// The connection closes after each response.
    var serialized: Data {
        var head = "HTTP/1.1 \(status.rawValue) \(status.reason)\r\n"
        if let header { head += "\(header.name): \(header.value)\r\n" }
        head += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        return Data(head.utf8) + body
    }
}
