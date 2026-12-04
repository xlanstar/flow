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
    private let handler: Handler
    private var source: (any DispatchSourceRead)?
    /// Of the socket file this server made, so `stop()` leaves a newer Flow's in place.
    private var inode: ino_t?

    public init(path: String? = nil, handler: @escaping Handler) {
        self.path = path ?? CommandChannel.socketPath
        self.handler = handler
    }

    /// Replaces any socket at the path: a Flow that crashed leaves its file, and with two running the newest serves.
    public func start() throws(POSIXError) {
        stop()
        guard let address = CommandChannel.address(path) else { throw POSIXError(.ENAMETOOLONG) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw .current }
        unlink(path)
        guard CommandChannel.withAddress(address, { bind(fd, $0, $1) }) == 0, chmod(path, 0o600) == 0, listen(fd, 8) == 0 else {
            let error = POSIXError.current
            close(fd)
            throw error
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var info = stat()
        inode = stat(path, &info) == 0 ? info.st_ino : nil

        source = Self.serve(fd, handler)
    }

    /// Commands already received still run.
    public func stop() {
        source?.cancel()
        source = nil
        var info = stat()
        if let inode, stat(path, &info) == 0, info.st_ino == inode { unlink(path) }
        inode = nil
    }

    // Off the main thread: reading a line blocks until the client sends it. Nonisolated: handlers formed in a main actor
    // method would be main actor isolated and never run on the source's queue.
    private nonisolated static func serve(_ fd: Int32, _ handler: @escaping Handler) -> any DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "dev.lanstar.flow.command-server"))
        source.setEventHandler { acceptAll(fd, handler) }
        source.setCancelHandler { close(fd) }
        source.resume()
        return source
    }

    private nonisolated static func acceptAll(_ listener: Int32, _ handler: @escaping Handler) {
        while true {
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return }
            // The directory already keeps other users out; this also covers a socket path chosen elsewhere.
            var uid = uid_t()
            var gid = gid_t()
            CommandChannel.configure(fd, timeout: 2)
            guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else {
                close(fd)
                continue
            }
            let line: String
            do {
                line = try CommandChannel.readLine(fd)
            } catch {
                // Else the client sees only the connection close.
                if error == .tooLong { CommandChannel.writeLine(CommandChannel.errorPrefix + CommandChannel.tooLong, to: fd) }
                close(fd)
                continue
            }
            Task {
                let error = await handler(line)
                CommandChannel.writeLine(error.map { CommandChannel.errorPrefix + $0 } ?? CommandChannel.ok, to: fd)
                close(fd)
            }
        }
    }
}
