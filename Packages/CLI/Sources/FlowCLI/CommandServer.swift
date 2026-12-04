public import Foundation

/// Flow's end of the command socket: runs each line through `handler`, which returns an error message or `nil`.
///
/// ```swift
/// let server = CommandServer { line in await run(line) }
/// try server.start()
/// ```
@MainActor
public final class CommandServer {
    public typealias Handler = @MainActor (String) async -> String?

    private let path: String
    private let lineTimeout: TimeInterval
    private let handler: Handler
    private var source: (any DispatchSourceRead)?
    /// Of the socket file this server made, so `stop()` leaves a newer Flow's in place.
    private var inode: ino_t?

    public convenience init(path: String? = nil, handler: @escaping Handler) {
        self.init(path: path, lineTimeout: 2, handler: handler)
    }

    /// `lineTimeout`: from connecting to the end of the line, so a client that trickles bytes is cut off too.
    init(path: String?, lineTimeout: TimeInterval, handler: @escaping Handler) {
        self.path = path ?? CommandChannel.socketPath
        self.lineTimeout = lineTimeout
        self.handler = handler
    }

    /// Replaces any socket at the path: a Flow that crashed leaves its file, and with two running the newest serves.
    public func start() throws(POSIXError) {
        stop()
        guard let address = CommandChannel.address(path) else { throw POSIXError(.ENAMETOOLONG) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw .current }
        unlink(path)
        guard CommandChannel.withAddress(address, { bind(fd, $0, $1) }) == 0, chmod(path, 0o600) == 0, listen(fd, SOMAXCONN) == 0 else {
            let error = POSIXError.current
            close(fd)
            throw error
        }
        CommandChannel.setBlocking(fd, false)
        var info = stat()
        inode = stat(path, &info) == 0 ? info.st_ino : nil

        source = Self.serve(fd, lineTimeout: lineTimeout, handler)
    }

    /// Commands already received, or still arriving, still run.
    public func stop() {
        source?.cancel()
        source = nil
        var info = stat()
        if let inode, stat(path, &info) == 0, info.st_ino == inode { unlink(path) }
        inode = nil
    }

    // Off the main thread, though nothing here blocks. Nonisolated: handlers formed in a main actor method would be main
    // actor isolated and never run on the source's queue.
    private nonisolated static func serve(_ fd: Int32, lineTimeout: TimeInterval, _ handler: @escaping Handler) -> any DispatchSourceRead {
        let queue = DispatchQueue(label: "dev.lanstar.flow.command-server")
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { acceptAll(fd, queue: queue, lineTimeout: lineTimeout, handler) }
        source.setCancelHandler { close(fd) }
        source.resume()
        return source
    }

    private nonisolated static func acceptAll(_ listener: Int32, queue: DispatchQueue, lineTimeout: TimeInterval, _ handler: @escaping Handler) {
        while true {
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return }
            // The directory already keeps other users out; this also covers a socket path chosen elsewhere.
            var uid = uid_t()
            var gid = gid_t()
            guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else {
                close(fd)
                continue
            }
            CommandConnection(fd, queue: queue).start(lineTimeout: lineTimeout, handler)
        }
    }
}

/// One client until its line is in. Reads bytes as they arrive, so a slow client holds up neither the accept loop nor
/// other clients.
// @unchecked Sendable: after `start`, touched only on `queue`, a serial queue.
private final class CommandConnection: @unchecked Sendable {
    private let fd: Int32
    private let queue: DispatchQueue
    private let source: any DispatchSourceRead
    /// Cancelled with `source`, so a finished connection is freed at once rather than at the deadline.
    private let deadline: any DispatchSourceTimer
    private var buffer = CommandChannel.LineBuffer()
    private var result: Result<String, CommandChannel.ReadError>?

    init(_ fd: Int32, queue: DispatchQueue) {
        self.fd = fd
        self.queue = queue
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        deadline = DispatchSource.makeTimerSource(queue: queue)
    }

    func start(lineTimeout: TimeInterval, _ handler: @escaping CommandServer.Handler) {
        // Timeouts for the reply; nonblocking until the line is in, so a read never waits.
        CommandChannel.configure(fd, timeout: 2)
        CommandChannel.setBlocking(fd, false)
        // The handlers keep `self` until both sources are cancelled.
        source.setEventHandler { self.receive() }
        source.setCancelHandler { self.finish(handler) }
        deadline.setEventHandler { self.end(.failure(.failed)) }
        deadline.schedule(deadline: .now() + lineTimeout)
        deadline.resume()
        source.resume()
    }

    private func receive() {
        var bytes = [UInt8](repeating: 0, count: 512)
        while result == nil {
            let count = bytes.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            if count < 0, errno == EAGAIN { return }
            do {
                guard count > 0 else { return try end(count == 0 ? .success(buffer.end()) : .failure(.failed)) }
                if let line = try buffer.append(bytes[..<count]) { end(.success(line)) }
            } catch {
                end(.failure(error))
            }
        }
    }

    private func end(_ result: Result<String, CommandChannel.ReadError>) {
        guard self.result == nil else { return }
        self.result = result
        deadline.cancel()
        source.cancel()
    }

    // In the cancel handler: Dispatch needs the descriptor open until then.
    private func finish(_ handler: @escaping CommandServer.Handler) {
        let fd = fd
        switch result {
        case .success(let line):
            CommandChannel.setBlocking(fd, true)
            Task {
                let error = await handler(line)
                CommandChannel.writeLine(error.map { CommandChannel.errorPrefix + $0 } ?? CommandChannel.ok, to: fd)
                close(fd)
            }
        case .failure(.tooLong):
            // Else the client sees only the connection close.
            CommandChannel.writeLine(CommandChannel.errorPrefix + CommandChannel.tooLong, to: fd)
            close(fd)
        default:
            close(fd)
        }
    }
}
