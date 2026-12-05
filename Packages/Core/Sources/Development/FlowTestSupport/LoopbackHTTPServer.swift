import Darwin
public import Foundation
import Synchronization

/// An HTTP/1.1 server on 127.0.0.1 for network source tests, so they need no network: serves one body, or files by path,
/// answering range requests unless told not to, and can ask for a user and password, answer a status, stall, pause, or
/// drop the connection as a failing server would. One request per connection.
///
/// ```swift
/// let server = try LoopbackHTTPServer(body: data)
/// defer { server.stop() }
/// var behavior = LoopbackHTTPServer.Behavior()
/// behavior.pausesAt = 4096
/// server.update(behavior)
/// ```
// @unchecked: everything mutable is behind `state`.
public final class LoopbackHTTPServer: @unchecked Sendable {
    /// How the server answers; `update(_:)` changes it for every connection, also ones in progress.
    public struct Behavior: Sendable {
        /// Answers this status with an empty body instead of the media.
        public var status: Int?
        /// Answers `Range` with 206; otherwise always 200 with the whole body and no `Accept-Ranges`.
        public var acceptsRanges = true
        /// Reads the request and does not answer until `release()`.
        public var stallsBeforeResponse = false
        /// As `stallsBeforeResponse`, for requests of these paths only.
        public var stalledPaths: Set<String> = []
        /// Stops sending at this body offset until `release()`.
        public var pausesAt: Int64?
        /// Closes the connection once a response reaches this body offset; then cleared.
        public var dropsAt: Int64?
        /// Answers 401 with a Basic challenge unless the request's `Authorization` carries this `user:password`.
        public var credentials: String?

        public init() {}
    }

    /// A request the server read.
    public struct Request: Sendable, Equatable {
        public var path: String
        /// The first byte of its `Range`; `nil` without one.
        public var rangeStart: Int64?
        /// The `user:password` of its Basic `Authorization`; `nil` without one.
        public var credentials: String?

        public init(path: String, rangeStart: Int64?, credentials: String? = nil) {
            self.path = path
            self.rangeStart = rangeStart
            self.credentials = credentials
        }
    }

    private struct State {
        /// By request path, without the query; `nil` serves `body` for every path.
        var files: [String: Data]?
        var behavior = Behavior()
        var requests: [Request] = []
        var connections: Set<Int32> = []
        var stopped = false
    }

    public let port: UInt16
    private let body: Data
    private let listener: Int32
    private let state = Mutex(State())

    /// Listens on an ephemeral port of 127.0.0.1 and serves `body` for every path.
    public convenience init(body: Data) throws {
        try self.init(body: body, files: nil)
    }

    /// Serves `files` by path (`/hls/ts0.ts`), 404 for others.
    public convenience init(files: [String: Data]) throws {
        try self.init(body: Data(), files: files)
    }

    private init(body: Data, files: [String: Data]?) throws {
        self.body = body
        state.withLock { $0.files = files }
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        guard listener >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(listener, 16) == 0 else {
            let code = errno
            close(listener)
            throw POSIXError(.init(rawValue: code) ?? .EIO)
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) }
        }
        self.listener = listener
        port = UInt16(bigEndian: address.sin_port)
        let thread = Thread { [self] in acceptLoop() }
        thread.name = "LoopbackHTTPServer"
        thread.start()
    }

    deinit {
        stop()
    }

    /// `http://127.0.0.1:<port>/<name>`.
    public func url(_ name: String = "media.mp4") -> URL {
        URL(string: "http://127.0.0.1:\(port)/\(name)").unsafelyUnwrapped
    }

    public var behavior: Behavior { state.withLock(\.behavior) }

    public func update(_ behavior: Behavior) {
        state.withLock { $0.behavior = behavior }
    }

    /// Serves `data` at `path` from the next request on, as a live playlist changes; `nil` removes it.
    public func setFile(_ path: String, to data: Data?) {
        state.withLock { $0.files?[path] = data }
    }

    /// Ends a stall or pause, for this and later connections.
    public func release() {
        state.withLock {
            $0.behavior.stallsBeforeResponse = false
            $0.behavior.stalledPaths = []
            $0.behavior.pausesAt = nil
        }
    }

    /// The requests read so far, in order.
    public var requests: [Request] { state.withLock(\.requests) }

    /// Closes the listener and every connection; idempotent.
    public func stop() {
        let connections = state.withLock { state -> Set<Int32> in
            guard !state.stopped else { return [] }
            state.stopped = true
            return state.connections
        }
        for connection in connections { shutdown(connection, SHUT_RDWR) }
    }

    private var isStopped: Bool { state.withLock(\.stopped) }

    // MARK: Connections

    private func acceptLoop() {
        var descriptor = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        while !isStopped {
            guard poll(&descriptor, 1, 20) > 0 else { continue }
            let connection = accept(listener, nil, nil)
            guard connection >= 0 else { continue }
            var on: Int32 = 1
            setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            let added = state.withLock { state in
                if !state.stopped { state.connections.insert(connection) }
                return !state.stopped
            }
            guard added else {
                close(connection)
                break
            }
            let thread = Thread { [self] in
                serve(connection)
                state.withLock { _ = $0.connections.remove(connection) }
                close(connection)
            }
            thread.start()
        }
        close(listener)
    }

    private func serve(_ connection: Int32) {
        guard let request = readRequest(connection) else { return }
        state.withLock { $0.requests.append(request) }
        let path = String(request.path.prefix { $0 != "?" })
        guard wait(while: { $0.stallsBeforeResponse || $0.stalledPaths.contains(path) }) else { return }
        let (behavior, files) = state.withLock { ($0.behavior, $0.files) }
        if let credentials = behavior.credentials, request.credentials != credentials {
            _ = send(connection, "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"Flow\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            return
        }
        let body: Data? = if let files { files[path] } else { body }
        guard let body, behavior.status == nil else {
            _ = send(connection, "HTTP/1.1 \(behavior.status ?? 404) Status\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            return
        }
        let count = Int64(body.count)
        var start: Int64 = 0
        var head: String
        if behavior.acceptsRanges, let rangeStart = request.rangeStart {
            guard rangeStart < count else {
                _ = send(connection, "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(count)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                return
            }
            start = rangeStart
            head = "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(start)-\(count - 1)/\(count)\r\n"
        } else {
            head = "HTTP/1.1 200 OK\r\n"
        }
        if behavior.acceptsRanges { head += "Accept-Ranges: bytes\r\n" }
        head += "Content-Length: \(count - start)\r\nContent-Type: application/octet-stream\r\nConnection: close\r\n\r\n"
        guard send(connection, head) else { return }
        sendBody(body, to: connection, from: start)
    }

    private func sendBody(_ body: Data, to connection: Int32, from start: Int64) {
        var offset = start
        let count = Int64(body.count)
        while offset < count {
            guard wait(while: { behavior in behavior.pausesAt.map { offset >= $0 } ?? false }) else { return }
            let (drops, behavior) = state.withLock { state -> (Bool, Behavior) in
                guard let dropsAt = state.behavior.dropsAt, offset >= dropsAt else { return (false, state.behavior) }
                state.behavior.dropsAt = nil
                return (true, state.behavior)
            }
            if drops { return }
            // Stops at the next pause or drop, so they hit the exact offset.
            let limits = [offset + 16 * 1024, count, behavior.pausesAt, behavior.dropsAt].compactMap(\.self).filter { $0 > offset }
            let end = limits.min() ?? count
            let sent = body.withUnsafeBytes { bytes in
                Darwin.send(connection, bytes.baseAddress.unsafelyUnwrapped + Int(offset), Int(end - offset), 0)
            }
            guard sent > 0 else { return }
            offset += Int64(sent)
        }
    }

    /// Waits while `condition` holds; `false` once stopped.
    private func wait(while condition: (Behavior) -> Bool) -> Bool {
        while true {
            let (stopped, holds) = state.withLock { ($0.stopped, condition($0.behavior)) }
            if stopped { return false }
            if !holds { return true }
            Thread.sleep(forTimeInterval: 0.005)
        }
    }

    private func readRequest(_ connection: Int32) -> Request? {
        var bytes: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 4096)
        let end = Array("\r\n\r\n".utf8)
        while bytes.count < 64 * 1024 {
            let count = recv(connection, &buffer, buffer.count, 0)
            guard count > 0 else { return nil }
            bytes += buffer[..<count]
            guard bytes.count >= end.count, bytes.indices.dropLast(end.count - 1).contains(where: { bytes[$0..<$0 + end.count].elementsEqual(end) })
            else { continue }
            let lines = String(decoding: bytes, as: UTF8.self).components(separatedBy: "\r\n")
            let parts = lines.first?.split(separator: " ") ?? []
            guard parts.count >= 2 else { return nil }
            var rangeStart: Int64?
            var credentials: String?
            for line in lines.dropFirst() {
                let lowercased = line.lowercased()
                if lowercased.hasPrefix("range:") {
                    let value = line.dropFirst("range:".count).trimmingCharacters(in: .whitespaces)
                    if value.hasPrefix("bytes="), let dash = value.firstIndex(of: "-") {
                        rangeStart = Int64(value[value.index(value.startIndex, offsetBy: 6)..<dash])
                    }
                } else if lowercased.hasPrefix("authorization: basic ") {
                    credentials = Data(base64Encoded: String(line.dropFirst("authorization: basic ".count)))
                        .map { String(decoding: $0, as: UTF8.self) }
                }
            }
            return Request(path: String(parts[1]), rangeStart: rangeStart, credentials: credentials)
        }
        return nil
    }

    private func send(_ connection: Int32, _ text: String) -> Bool {
        let bytes = Array(text.utf8)
        return bytes.withUnsafeBytes { Darwin.send(connection, $0.baseAddress, $0.count, 0) } == bytes.count
    }
}
