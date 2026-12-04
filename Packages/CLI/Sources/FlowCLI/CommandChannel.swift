import Foundation

/// The Unix socket over which `flow --command` runs a command line in Flow (docs/cli.md#command). Per
/// connection one line each way: the command (`seek 10`), then `ok` or `error: <message>`.
enum CommandChannel {
    /// In the user's private temporary directory (mode 0700), so only the user can connect; the same for every process
    /// of the user, unlike `TMPDIR`.
    static var socketPath: String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let directory = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count) > 0
            ? String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            : NSTemporaryDirectory()
        return URL(filePath: directory, directoryHint: .isDirectory).appending(path: "dev.lanstar.flow.sock").path
    }

    static let ok = "ok"
    static let errorPrefix = "error: "
    /// Longest command line in UTF-8 bytes, without its newline: a command is one short line.
    static let maximumLength = 4096
    /// The reply to a line longer than `maximumLength`.
    static let tooLong = "command too long"

    enum ReadError: Error {
        /// Longer than the maximum length.
        case tooLong
        /// Read error, timeout, or nothing before EOF.
        case failed
    }

    /// `nil` if `path` does not fit in `sun_path`.
    static func address(_ path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        // Room for the terminating zero `sockaddr_un()` leaves.
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return address
    }

    /// `bind` or `connect`.
    static func withAddress(_ address: sockaddr_un, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        withUnsafePointer(to: address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }

    /// Blocking with timeouts, and no SIGPIPE when the other end is gone.
    static func configure(_ fd: Int32, timeout seconds: Int) {
        setBlocking(fd, true)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    static func setBlocking(_ fd: Int32, _ blocking: Bool) {
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, blocking ? flags & ~O_NONBLOCK : flags | O_NONBLOCK)
    }

    /// The line without its newline, or the text before EOF; at most `maximumLength` bytes without the newline.
    static func readLine(_ fd: Int32, maximumLength: Int = maximumLength) throws(ReadError) -> String {
        var buffer = LineBuffer(maximumLength: maximumLength)
        var bytes = [UInt8](repeating: 0, count: 512)
        while true {
            let count = bytes.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else {
                guard count == 0 else { throw .failed }
                return try buffer.end()
            }
            if let line = try buffer.append(bytes[..<count]) { return line }
        }
    }

    /// A line as its bytes arrive.
    struct LineBuffer {
        private let maximumLength: Int
        private var data: [UInt8] = []

        init(maximumLength: Int = CommandChannel.maximumLength) {
            self.maximumLength = maximumLength
        }

        /// The line without its newline, once `bytes` complete it.
        mutating func append(_ bytes: ArraySlice<UInt8>) throws(ReadError) -> String? {
            data.append(contentsOf: bytes)
            if let newline = data.firstIndex(of: UInt8(ascii: "\n")) {
                guard newline <= maximumLength else { throw .tooLong }
                return String(decoding: data[..<newline], as: UTF8.self)
            }
            guard data.count <= maximumLength else { throw .tooLong }
            return nil
        }

        /// At EOF: the text before it.
        func end() throws(ReadError) -> String {
            guard !data.isEmpty else { throw .failed }
            return String(decoding: data, as: UTF8.self)
        }
    }

    @discardableResult
    static func writeLine(_ line: String, to fd: Int32) -> Bool {
        let data = Data((line + "\n").utf8)
        var sent = 0
        while sent < data.count {
            let count = data[sent...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return false }
            sent += count
        }
        return true
    }
}

extension POSIXError {
    static var current: POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
