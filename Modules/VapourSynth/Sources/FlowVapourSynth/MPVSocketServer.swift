import Dispatch
import Foundation

/// A Unix socket of lines, as mpv's JSON IPC uses it: one JSON object per line each way, connections kept open. Serves
/// the first of the paths no process listens on, to this user only.
// @unchecked Sendable: all state is used on `queue` only.
final class MPVSocketServer: @unchecked Sendable {
    /// Clients are named by descriptor: it is closed and forgotten together on `queue`, so no write reaches a reused one.
    typealias LineHandler = @Sendable (_ client: Int32, _ line: Data) -> Void
    typealias CloseHandler = @Sendable (_ client: Int32) -> Void

    /// Sockets, reads, and writes; a write may wait up to its timeout for a slow client.
    let queue = DispatchQueue(label: "Flow.VapourSynth.MPVIPC", qos: .utility)
    private let onLine: LineHandler
    private let onClose: CloseHandler
    private var listener: (any DispatchSourceRead)?
    private var path: String?
    /// Of the socket file made, so `stop()` leaves another program's in place.
    private var inode: ino_t = 0
    private struct Client {
        let fd: Int32
        let source: any DispatchSourceRead
        /// Received after the last newline.
        var pending: [UInt8] = []
    }

    /// Usually one, SVP Manager; an array rather than a dictionary keeps the binary small.
    private var clients: [Client] = []
    private var buffer = [UInt8](repeating: 0, count: 4096)

    init(onLine: @escaping LineHandler, onClose: @escaping CloseHandler) {
        self.onLine = onLine
        self.onClose = onClose
    }

    /// On `queue`: binds the first path no live process listens on, replacing a stale file; `nil` if none.
    func start(paths: [String]) -> String? {
        for path in paths {
            guard let address = Self.address(path), !Self.isListening(address) else { continue }
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            unlink(path)
            var info = stat()
            guard Self.withAddress(address, { bind(fd, $0, $1) }) == 0, chmod(path, 0o600) == 0, listen(fd, 4) == 0,
                  stat(path, &info) == 0 else {
                close(fd)
                continue
            }
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
            let listener = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            listener.setEventHandler { [weak self] in self?.acceptAll(fd) }
            listener.setCancelHandler { close(fd) }
            listener.resume()
            (self.listener, self.path, inode) = (listener, path, info.st_ino)
            return path
        }
        return nil
    }

    /// On `queue`: closes the socket and its clients, without calling `onClose`.
    func stop() {
        listener?.cancel()
        listener = nil
        for client in clients {
            client.source.cancel()
        }
        clients = []
        var info = stat()
        if let path, stat(path, &info) == 0, info.st_ino == inode { unlink(path) }
        path = nil
    }

    /// Any thread: queues `line` and a newline.
    func send(_ line: Data, to client: Int32) {
        queue.async { [self] in
            guard clients.contains(where: { $0.fd == client }) else { return }
            let sent = (line + [0x0A]).withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress else { return true }
                var offset = 0
                while offset < bytes.count {
                    let count = write(client, base + offset, bytes.count - offset)
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { return false }
                    offset += count
                }
                return true
            }
            if !sent { closed(client) }
        }
    }

    private func acceptAll(_ listener: Int32) {
        while true {
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return }
            var uid = uid_t()
            var gid = gid_t()
            // /tmp is shared: the file's mode keeps other users out, this also covers a file they swapped in.
            guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else {
                close(fd)
                continue
            }
            // Blocking writes with a timeout; no SIGPIPE when the client is gone.
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.read(fd) }
            source.setCancelHandler { close(fd) }
            clients.append(Client(fd: fd, source: source))
            source.resume()
        }
    }

    private func read(_ client: Int32) {
        let count = buffer.withUnsafeMutableBytes { Darwin.read(client, $0.baseAddress, $0.count) }
        if count < 0, errno == EINTR || errno == EAGAIN { return }
        guard count > 0, let index = clients.firstIndex(where: { $0.fd == client }) else { return closed(client) }
        var pending = clients[index].pending
        clients[index].pending = []
        pending += buffer[..<count]
        var start = 0
        while let newline = pending[start...].firstIndex(of: 0x0A) {
            if newline > start { onLine(client, Data(pending[start..<newline])) }
            start = newline + 1
        }
        pending.removeFirst(start)
        // A request is one short line; a client sending more is not mpv's.
        guard pending.count <= 64 * 1024 else { return closed(client) }
        clients[index].pending = pending
    }

    private func closed(_ client: Int32) {
        guard let index = clients.firstIndex(where: { $0.fd == client }) else { return }
        clients.remove(at: index).source.cancel()
        onClose(client)
    }

    /// Whether a process accepts connections at `address`: IINA or mpv may use the path.
    private static func isListening(_ address: sockaddr_un) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        return fd >= 0 && withAddress(address) { connect(fd, $0, $1) } == 0
    }

    /// `nil` if `path` does not fit in `sun_path`.
    static func address(_ path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return address
    }

    static func withAddress(_ address: sockaddr_un, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        withUnsafePointer(to: address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }
}
