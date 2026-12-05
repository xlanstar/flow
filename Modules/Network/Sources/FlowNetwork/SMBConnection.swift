import Darwin
import smb2

/// An SMB session with one file open for reading, through libsmb2's async API on the thread reading an `SMBSource`
/// (docs/architecture/modules.md#network).
///
/// libsmb2 never blocks once connected: `run(until:)` polls its sockets together with `cancellation`, so `cancel()` from
/// another thread ends any wait, and gives up after `timeout` seconds without traffic. One thread at a time; replies and
/// their callbacks arrive only inside `run(until:)`.
final class SMBConnection {
    private let context: OpaquePointer
    private let cancellation: PollLatch
    private let timeout: Double
    private var file: OpaquePointer?
    private let attributes = UnsafeMutablePointer<smb2_stat_64>.allocate(capacity: 1)
    /// `cancellation` and libsmb2's sockets: several while it tries a host's addresses in parallel.
    private let descriptors = UnsafeMutableBufferPointer<pollfd>.allocate(capacity: 9)
    /// Set once libsmb2 fails to service a socket, after which the context is unusable.
    private var broken: SMBSourceError?
    /// The file's size.
    private(set) var length: Int64 = 0
    /// The most a read may ask for.
    private(set) var maximumRead = 0

    init(cancellation: PollLatch, timeout: Double) throws(SMBSourceError) {
        guard let context = smb2_init_context() else { throw .failed(.ENOMEM, "smb2_init_context failed") }
        self.context = context
        self.cancellation = cancellation
        self.timeout = timeout
        // libsmb2 writes without MSG_NOSIGNAL: a server closing the connection must not raise SIGPIPE.
        smb2_fd_event_callbacks(context, { _, socket, command in
            guard command == SMB2_ADD_FD else { return }
            var on: Int32 = 1
            setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        }, nil)
    }

    deinit {
        // Fails the requests in flight, whose callbacks run here, and closes the connection with the file.
        smb2_destroy_context(context)
        attributes.deallocate()
        descriptors.deallocate()
    }

    /// Logs on to `location`'s share and opens its file read-only.
    func open(_ location: SMBLocation) throws(SMBSourceError) {
        if let domain = location.domain { smb2_set_domain(context, domain) }
        if let password = location.password { smb2_set_password(context, password) }
        // Without a user libsmb2 would log on as the Mac's user; Finder and Samba take "Guest" for no account.
        let user = location.user ?? "Guest"
        try perform { smb2_connect_share_async(context, location.server, location.share, user, replied, $0) }
        file = try OpaquePointer(perform { smb2_open_async(context, location.path, O_RDONLY, replied, $0) })
        try perform { smb2_fstat_async(context, file, attributes, replied, $0) }
        guard attributes.pointee.smb2_type != SMB2_TYPE_DIRECTORY else { throw .failed(.EISDIR, "\(location.path) is a directory") }
        length = Int64(clamping: attributes.pointee.smb2_size)
        maximumRead = Int(smb2_get_max_read_size(context))
    }

    /// Starts reading `count` bytes at `offset` into `block`; its state changes in a later `run(until:)`.
    func read(into block: SMBBlock, count: Int, at offset: Int64) throws(SMBSourceError) {
        if let broken { throw broken }
        block.start(at: offset, count: count)
        let pending = Unmanaged.passRetained(block).toOpaque()
        let result = smb2_pread_async(context, file, block.bytes, UInt32(count), UInt64(offset), blockRead, pending)
        guard result >= 0 else {
            Unmanaged<SMBBlock>.fromOpaque(pending).release()
            block.complete(status: result)
            throw failure(result)
        }
    }

    /// The error for a callback's negative `status`.
    func failure(_ status: Int32) -> SMBSourceError {
        let message = smb2_get_error(context).map { String(cString: $0) } ?? "libsmb2 failed"
        // libsmb2 maps STATUS_LOGON_FAILURE to ECONNREFUSED, which reads as an unreachable server.
        if -status == ECONNREFUSED, UInt32(bitPattern: smb2_get_nterror(context)) == SMB2_STATUS_LOGON_FAILURE {
            return .failed(.EAUTH, message)
        }
        return .failed(POSIXErrorCode(rawValue: -status) ?? .EIO, message)
    }

    /// Services libsmb2 until `done()` holds; throws if cancelled, the connection breaks, or `timeout` seconds pass
    /// without traffic.
    func run(until done: () -> Bool) throws(SMBSourceError) {
        var lastTraffic = ContinuousClock.now
        while !done() {
            if let broken { throw broken }
            guard !cancellation.isFired else { throw .cancelled }
            let (count, nextAddress) = try prepareDescriptors()
            let left = PollLatch.milliseconds(.seconds(timeout) - lastTraffic.duration(to: .now))
            guard left > 0 else { throw breaking(.failed(.ETIMEDOUT, "no reply in \(timeout) s")) }
            let wait = nextAddress >= 0 ? min(left, nextAddress) : left
            let ready = poll(descriptors.baseAddress, nfds_t(count + 1), wait)
            if ready < 0, errno == EINTR { continue }
            guard ready >= 0 else { throw breaking(.failed(POSIXErrorCode(rawValue: errno) ?? .EIO, "poll failed")) }
            guard descriptors[0].revents == 0 else { throw .cancelled }
            if ready > 0 { lastTraffic = .now }
            try service(sockets: count, nextAddressDue: ready == 0 && wait == nextAddress)
        }
    }

    /// Fills `descriptors` with `cancellation` and libsmb2's sockets; returns their count and the milliseconds until
    /// libsmb2 tries the host's next address, -1 once connected.
    private func prepareDescriptors() throws(SMBSourceError) -> (count: Int, nextAddress: Int32) {
        var count = 0
        var nextAddress: Int32 = -1
        guard let sockets = smb2_get_fds(context, &count, &nextAddress), count > 0 else {
            throw breaking(.failed(.ENOTCONN, "no connection"))
        }
        count = min(count, descriptors.count - 1)
        let events = Int16(smb2_which_events(context))
        descriptors[0] = pollfd(fd: cancellation.descriptor, events: Int16(POLLIN), revents: 0)
        for index in 0..<count {
            descriptors[index + 1] = pollfd(fd: sockets[index], events: events, revents: 0)
        }
        return (count, nextAddress)
    }

    /// Services the first socket `poll` found ready, or else lets libsmb2 try the next address once that is due.
    private func service(sockets count: Int, nextAddressDue: Bool) throws(SMBSourceError) {
        let result: Int32
        if let ready = descriptors[1...count].first(where: { $0.revents != 0 }) {
            // One socket a pass: servicing it may close the others.
            result = smb2_service_fd(context, ready.fd, Int32(ready.revents))
        } else if nextAddressDue {
            result = smb2_service_fd(context, -1, 0)
        } else {
            return
        }
        if result < 0 { throw breaking(lost()) }
    }

    // MARK: Requests

    /// Starts a request with a reply as its callback's data, and runs until it comes; returns its command data.
    @discardableResult
    private func perform(_ start: (UnsafeMutableRawPointer) -> Int32) throws(SMBSourceError) -> UnsafeMutableRawPointer? {
        let reply = SMBReply()
        let pending = Unmanaged.passRetained(reply).toOpaque()
        let result = start(pending)
        guard result >= 0 else {
            Unmanaged<SMBReply>.fromOpaque(pending).release()
            throw failure(result)
        }
        do {
            try run { reply.status != nil }
        } catch {
            // libsmb2 calls back before it reports the broken connection (a server closing it after a failed logon).
            guard error != .cancelled, reply.status != nil else { throw error }
        }
        if let status = reply.status, status < 0 { throw failure(status) }
        return reply.data
    }

    /// The connection broke: libsmb2's message, as a transient error.
    private func lost() -> SMBSourceError {
        .failed(.ECONNRESET, smb2_get_error(context).map { String(cString: $0) } ?? "connection lost")
    }

    private func breaking(_ error: SMBSourceError) -> SMBSourceError {
        if error.isTransient { broken = error }
        return error
    }
}

/// The reply to a request in flight; libsmb2 holds a retain until its callback.
private final class SMBReply {
    /// `nil` until the reply; then a count or 0 on success, a negated errno on failure.
    var status: Int32?
    var data: UnsafeMutableRawPointer?
}

private let replied: smb2_command_cb = { _, status, data, pending in
    let reply = Unmanaged<SMBReply>.fromOpaque(pending.unsafelyUnwrapped).takeRetainedValue()
    reply.status = status
    reply.data = data
}

private let blockRead: smb2_command_cb = { _, status, _, pending in
    Unmanaged<SMBBlock>.fromOpaque(pending.unsafelyUnwrapped).takeRetainedValue().complete(status: status)
}
