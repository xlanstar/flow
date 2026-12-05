import Darwin
import Foundation
import smb2
import Synchronization

/// An SMB2 server for `SMBSource` tests, through libsmb2's own server API, so they need no network: serves files from
/// memory in one share, to one user or to guests, and can stall reads or drop the connection as a failing server would.
///
/// libsmb2 keeps the server's connections in a process-wide list, so one server runs at a time (`.serialized` suites).
/// It listens on every interface (libsmb2 binds `INADDR_ANY`), at a port free on 127.0.0.1 a moment before.
// @unchecked: everything mutable is behind `state`; `server` belongs to the serving thread, but for `stop_requested`.
final class LoopbackSMBServer: @unchecked Sendable {
    /// How the server answers reads; `update(_:)` changes it for later requests.
    struct Behavior: Sendable {
        /// Holds every read until `release()`.
        var stallsReads = false
        /// Closes the connection at the first read at or past this offset; then cleared.
        var dropsAt: Int64?
    }

    /// A read the server answered or held.
    struct Read: Sendable, Equatable {
        var offset: Int64
        var count: Int
    }

    private struct State {
        var behavior = Behavior()
        var reads: [Read] = []
        var stopped = false
    }

    let port: UInt16
    let share: String
    private let files: [String: Data]
    /// File ids by index into this.
    private let names: [String]
    private let user: String?
    private let password: String?
    private let state = Mutex(State())
    /// `smb2_server`, followed by an unretained pointer to `self` for the handlers.
    private let server: UnsafeMutableRawPointer
    private let handlers = makeHandlers()
    private let done = DispatchSemaphore(value: 0)

    /// Serves `files` by path in `share`; to `user` with `password`, or to anyone as a guest without `user`. On `port`, as
    /// a restarted server, or else on a free one.
    init(share: String = "media", files: [String: Data], user: String? = nil, password: String? = nil, port: UInt16? = nil) throws {
        self.share = share
        self.files = files
        names = files.keys.sorted()
        self.user = user
        self.password = password
        self.port = try port ?? Self.freePort()
        let stride = MemoryLayout<smb2_server>.stride
        server = .allocate(byteCount: stride + MemoryLayout<UnsafeRawPointer>.size, alignment: 16)
        let typed = server.bindMemory(to: smb2_server.self, capacity: 1)
        typed.initialize(to: smb2_server())
        typed.pointee.handlers = handlers
        typed.pointee.port = self.port
        typed.pointee.allow_anonymous = user == nil ? 1 : 0
        // A logged-on client signs its requests.
        typed.pointee.signing_enabled = 1
        (server + stride).storeBytes(of: UnsafeRawPointer(Unmanaged.passUnretained(self).toOpaque()), as: UnsafeRawPointer.self)
        let thread = Thread { [self] in
            // A client closing its connection must not raise SIGPIPE in the test process.
            _ = smb2_serve_port(server.assumingMemoryBound(to: smb2_server.self), 4, { context, _ in
                var on: Int32 = 1
                setsockopt(smb2_get_fd(context), SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            }, nil)
            done.signal()
        }
        thread.name = "LoopbackSMBServer"
        thread.start()
        while typed.pointee.listener_ready == 0 {
            if done.wait(timeout: .now() + .milliseconds(5)) == .success {
                done.signal()
                throw POSIXError(.EADDRINUSE)
            }
        }
    }

    deinit {
        stop()
        server.deallocate()
        handlers.deallocate()
    }

    /// `smb://[user:password@]<host>:<port>/<share>/<path>`.
    func url(_ path: String = "media.mp4", user: String? = nil, password: String? = nil, host: String = "127.0.0.1") -> URL {
        var credentials = user.map { "\($0)@" } ?? ""
        if let user, let password { credentials = "\(user):\(password)@" }
        return URL(string: "smb://\(credentials)\(host):\(port)/\(share)/\(path)").unsafelyUnwrapped
    }

    func update(_ behavior: Behavior) {
        state.withLock { $0.behavior = behavior }
    }

    /// Ends a stall, for this and later reads.
    func release() {
        state.withLock { $0.behavior.stallsReads = false }
    }

    /// The reads so far, in order.
    var reads: [Read] { state.withLock(\.reads) }

    /// Ends stalls, closes every connection, and waits for the serving thread; idempotent.
    func stop() {
        let first = state.withLock { state in
            defer { state.stopped = true }
            return !state.stopped
        }
        guard first else { return }
        server.assumingMemoryBound(to: smb2_server.self).pointee.stop_requested = 1
        done.wait()
    }

    // MARK: Handlers

    fileprivate static func of(_ server: UnsafeMutablePointer<smb2_server>?) -> LoopbackSMBServer {
        let pointer = UnsafeMutableRawPointer(server.unsafelyUnwrapped) + MemoryLayout<smb2_server>.stride
        return Unmanaged<LoopbackSMBServer>.fromOpaque(pointer.load(as: UnsafeRawPointer.self)).takeUnretainedValue()
    }

    fileprivate func authorize(_ context: OpaquePointer?, user: String?) -> Int32 {
        guard let expected = self.user else { return 0 }
        guard user?.lowercased() == expected.lowercased() else { return -1 }
        smb2_set_password(context, password ?? "")
        return 0
    }

    fileprivate func connectTree(_ path: String) -> Bool {
        path.split(separator: "\\").last.map(String.init)?.lowercased() == share.lowercased()
    }

    /// The index of the file at `name` (backslash-separated), for its file id.
    fileprivate func fileIndex(_ name: String) -> Int? {
        names.firstIndex(of: name.replacingOccurrences(of: "\\", with: "/"))
    }

    fileprivate func file(_ index: Int) -> Data? {
        index < names.count ? files[names[index]] : nil
    }

    /// What to answer a read: stall until released or stopped, drop the connection, or send.
    fileprivate func read(offset: Int64, count: Int) -> ReadAnswer {
        let (behavior, stopped) = state.withLock { state in
            state.reads.append(Read(offset: offset, count: count))
            return (state.behavior, state.stopped)
        }
        if let dropsAt = behavior.dropsAt, offset >= dropsAt {
            state.withLock { $0.behavior.dropsAt = nil }
            return .drop
        }
        guard behavior.stallsReads, !stopped else { return .send }
        // The serving thread waits: libsmb2 serves every connection on it.
        while state.withLock({ $0.behavior.stallsReads && !$0.stopped }) {
            Thread.sleep(forTimeInterval: 0.005)
        }
        return state.withLock(\.stopped) ? .drop : .send
    }

    fileprivate enum ReadAnswer { case send, drop }

    private static func freePort() throws -> UInt16 {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { throw POSIXError(.EMFILE) }
        defer { close(socket) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socket, $0, length) == 0 && getsockname(socket, $0, &length) == 0
            }
        }
        guard bound else { throw POSIXError(.EADDRINUSE) }
        return UInt16(bigEndian: address.sin_port)
    }
}

/// Queues an error reply with `status` to the request being handled; the handler then returns 1.
private func replyError(_ context: OpaquePointer?, _ command: smb2_command, _ status: UInt32) -> Int32 {
    var error = smb2_error_reply()
    guard let pdu = smb2_cmd_error_reply_async(context, &error, UInt8(command.rawValue), Int32(bitPattern: status), nil, nil)
    else { return -1 }
    smb2_set_pdu_message_id(context, pdu, smb2_get_last_request_message_id(context))
    smb2_queue_pdu(context, pdu)
    return 1
}

private func fileID(_ index: Int) -> smb2_file_id {
    var id: smb2_file_id = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    id.0 = UInt8(index + 1)
    return id
}

private func fileIndex(_ id: smb2_file_id) -> Int { Int(id.0) - 1 }

/// A copy in malloc'd memory, as libsmb2's replies take.
private func mallocCopy<T>(_ value: T) -> UnsafeMutableRawPointer {
    let pointer = malloc(MemoryLayout<T>.size).unsafelyUnwrapped
    pointer.storeBytes(of: value, as: T.self)
    return pointer
}

private func makeHandlers() -> UnsafeMutablePointer<smb2_server_request_handlers> {
    var handlers = smb2_server_request_handlers()
    addSessionHandlers(&handlers)
    addFileHandlers(&handlers)
    addReadHandler(&handlers)
    let pointer = UnsafeMutablePointer<smb2_server_request_handlers>.allocate(capacity: 1)
    pointer.initialize(to: handlers)
    return pointer
}

/// Logon for the user or guests, the share, and what an SMB 3 client asks besides.
private func addSessionHandlers(_ handlers: inout smb2_server_request_handlers) {
    handlers.authorize_user = { server, context, user, _, _ in
        LoopbackSMBServer.of(server).authorize(context, user: user.map { String(cString: $0) })
    }
    handlers.session_established = { _, _ in 0 }
    handlers.logoff_cmd = { _, _ in 0 }
    handlers.tree_connect_cmd = { server, context, request, reply in
        guard let request, let path = request.pointee.path else { return -1 }
        let name = String(decoding: UnsafeBufferPointer(start: path, count: Int(request.pointee.path_length) / 2), as: UTF16.self)
        guard LoopbackSMBServer.of(server).connectTree(name) else {
            return replyError(context, SMB2_TREE_CONNECT, SMB2_STATUS_BAD_NETWORK_NAME)
        }
        reply?.pointee.share_type = UInt8(SMB2_SHARE_TYPE_DISK)
        reply?.pointee.maximal_access = 0x0012_0089 // FILE_GENERIC_READ
        return 0
    }
    handlers.tree_disconnect_cmd = { _, _, _ in 0 }
    handlers.ioctl_cmd = { _, _, request, reply in
        // SMB 3.0 clients validate the negotiation; libsmb2 fills the reply.
        guard let request, let reply, request.pointee.ctl_code == SMB2_FSCTL_VALIDATE_NEGOTIATE_INFO else { return -1 }
        reply.pointee.ctl_code = request.pointee.ctl_code
        reply.pointee.file_id = request.pointee.file_id
        return 0
    }
    handlers.echo_cmd = { _, _ in 0 }
    handlers.cancel_cmd = { _, _ in 0 }
}

/// Opening, closing, and the size of the files.
private func addFileHandlers(_ handlers: inout smb2_server_request_handlers) {
    handlers.create_cmd = { server, context, request, reply in
        let name = request?.pointee.name.map { String(cString: $0) } ?? ""
        let loopback = LoopbackSMBServer.of(server)
        guard let index = loopback.fileIndex(name), let file = loopback.file(index) else {
            return replyError(context, SMB2_CREATE, SMB2_STATUS_OBJECT_NAME_NOT_FOUND)
        }
        reply?.pointee.create_action = 1 // FILE_OPENED
        reply?.pointee.end_of_file = UInt64(file.count)
        reply?.pointee.allocation_size = UInt64(file.count)
        reply?.pointee.file_attributes = UInt32(SMB2_FILE_ATTRIBUTE_NORMAL)
        reply?.pointee.file_id = fileID(index)
        return 0
    }
    handlers.close_cmd = { _, _, _, _ in 0 }
    handlers.query_info_cmd = { server, _, request, reply in
        guard let request, let reply, request.pointee.info_type == SMB2_0_INFO_FILE,
              let file = LoopbackSMBServer.of(server).file(fileIndex(request.pointee.file_id))
        else { return -1 }
        switch Int32(request.pointee.file_info_class) {
        case SMB2_FILE_ALL_INFORMATION:
            var info = smb2_file_all_info()
            info.basic.file_attributes = UInt32(SMB2_FILE_ATTRIBUTE_NORMAL)
            info.standard.end_of_file = UInt64(file.count)
            info.standard.allocation_size = UInt64(file.count)
            info.standard.number_of_links = 1
            reply.pointee.output_buffer = mallocCopy(info)
            reply.pointee.output_buffer_length = UInt32(MemoryLayout<smb2_file_all_info>.size)
        case SMB2_FILE_ATTRIBUTE_TAG_INFORMATION:
            var info = smb2_file_attribute_tag_info()
            info.file_attributes = UInt32(SMB2_FILE_ATTRIBUTE_NORMAL)
            reply.pointee.output_buffer = mallocCopy(info)
            reply.pointee.output_buffer_length = UInt32(MemoryLayout<smb2_file_attribute_tag_info>.size)
        default:
            return -1
        }
        return 0
    }
}

/// Reads, as `Behavior` says.
private func addReadHandler(_ handlers: inout smb2_server_request_handlers) {
    handlers.read_cmd = { server, context, request, reply in
        guard let request, let reply else { return -1 }
        let loopback = LoopbackSMBServer.of(server)
        guard let file = loopback.file(fileIndex(request.pointee.file_id)) else {
            return replyError(context, SMB2_READ, SMB2_STATUS_INVALID_HANDLE)
        }
        let offset = Int64(request.pointee.offset)
        guard offset < file.count else { return replyError(context, SMB2_READ, SMB2_STATUS_END_OF_FILE) }
        let count = min(Int(request.pointee.length), file.count - Int(offset))
        switch loopback.read(offset: offset, count: count) {
        case .drop:
            shutdown(smb2_get_fd(context), SHUT_RDWR)
            return -1
        case .send:
            let data = malloc(count).unsafelyUnwrapped.assumingMemoryBound(to: UInt8.self)
            file.copyBytes(to: data, from: Int(offset)..<Int(offset) + count)
            reply.pointee.data = data
            reply.pointee.data_length = UInt32(count)
            return 0
        }
    }
}
