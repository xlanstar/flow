import Darwin
import FlowDiagnostics
import FlowModuleAPI
import Foundation
import os
import Synchronization

/// SMB `MediaSource` through libsmb2, in process (docs/architecture/modules.md#network).
///
/// `connect()` resolves the host, logs on to the share, and opens the file. Reads come from blocks of up to `blockSize`
/// bytes, requested `blocksAhead` ahead of the read in parallel; one block is kept behind it, so probes and container
/// headers that step back read no network. A read elsewhere requests a block there and lets the requests in flight
/// elsewhere finish unread. A broken or silent connection reconnects where the read stands after a growing delay, up to
/// `maximumRetries` times without a block in between. `cancel()` ends any wait on the network, and every later call
/// throws.
// @unchecked: `isSeekable` and `length` are written only in `connect()`, before the core shares the source; the reader
// state (`connection`, `blocks`) belongs to the one thread reading at a time (the control plane in `connect`, then the
// Demux or thumbnail thread); `cancel()` touches only the latch.
final class SMBSource: MediaSource, @unchecked Sendable {
    struct Configuration: Sendable {
        /// Bytes a read request asks for, at most the server's maximum.
        var blockSize = 1 << 20
        /// Blocks requested ahead of the one read.
        var blocksAhead = 3
        /// Reconnects in a row without a block before a read fails.
        var maximumRetries = 5
        /// Delay before the first reconnect; doubles each time, up to `maximumRetryDelay`.
        var retryDelay = 0.5
        var maximumRetryDelay = 8.0
        /// Seconds a wait may go without traffic before the connection counts as lost.
        var timeout = 30.0
    }

    let url: URL
    private(set) var isSeekable = false
    private(set) var length: Int64?
    private let location: SMBLocation
    private let configuration: Configuration
    private let cancellation: PollLatch
    private var connection: SMBConnection?
    /// Allocated by `connect()`: the block read, `blocksAhead` after it, and one behind.
    private var blocks: [SMBBlock] = []
    private var blockSize = 0

    /// Control plane; sends nothing until `connect()`. Throws `invalidURL` unless `url` names a file in a share.
    init(url: URL, configuration: Configuration = Configuration()) throws(SMBSourceError) {
        guard let location = SMBLocation(url) else { throw .invalidURL }
        self.url = url
        self.location = location
        self.configuration = configuration
        cancellation = try PollLatch()
    }

    deinit {
        // Before the blocks: in-flight reads complete into them.
        connection = nil
    }

    func connect() throws {
        try checkCancelled()
        do {
            let connection = try makeConnection()
            self.connection = connection
            length = connection.length
            isSeekable = true
            blockSize = min(configuration.blockSize, connection.maximumRead > 0 ? connection.maximumRead : .max)
            blocks = (0..<configuration.blocksAhead + 2).map { _ in SMBBlock(capacity: blockSize) }
        } catch {
            connection = nil
            throw error
        }
    }

    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int {
        guard !buffer.isEmpty else { return 0 }
        var retries = 0
        while true {
            try checkCancelled()
            guard let length, offset < length else { return 0 }
            do {
                if let block = blocks.first(where: { $0.state == .filled && $0.requests(offset) }) {
                    // Short of the request only at the end of the file.
                    guard offset < block.end else { return 0 }
                    let count = block.copy(at: offset, into: buffer)
                    try readAhead(from: offset)
                    return count
                }
                if let block = blocks.first(where: { $0.state == .reading && $0.requests(offset) }) {
                    try connected().run { block.state != .reading }
                    if block.state == .failed { throw try connected().failure(block.status) }
                    retries = 0
                    continue
                }
                for block in blocks where block.state == .reading && !isWanted(block, from: offset) {
                    block.state = .abandoned
                }
                guard let block = reusableBlock(from: offset) ?? blocks.first(where: { $0.state == .filled }) else {
                    // Every block is on its way for other spans.
                    try connected().run { blocks.contains { $0.state == .free || $0.state == .failed } }
                    continue
                }
                try connected().read(into: block, count: Int(min(Int64(blockSize), length - offset)), at: offset)
                try readAhead(from: offset)
            } catch let failure as SMBSourceError {
                try reconnect(after: failure, retries: &retries)
            }
        }
    }

    func cancel() {
        cancellation.fire()
    }

    // MARK: Reader

    private func checkCancelled() throws(SMBSourceError) {
        guard cancellation.isFired else { return }
        connection = nil
        throw .cancelled
    }

    private func connected() throws(SMBSourceError) -> SMBConnection {
        guard let connection else { throw .failed(.ENOTCONN, "not connected") }
        return connection
    }

    /// Every connection, reconnects too, resolves the host first: a cold cache after a network change must not leave the
    /// reader in libsmb2's lookup, which `cancel()` cannot end.
    private func makeConnection() throws(SMBSourceError) -> SMBConnection {
        try SMBHostLookup.resolve(location.host, cancellation: cancellation, timeout: configuration.timeout)
        let connection = try SMBConnection(cancellation: cancellation, timeout: configuration.timeout)
        try connection.open(location)
        return connection
    }

    /// The span reads from `offset` want: its block and `blocksAhead` more.
    private func isWanted(_ block: SMBBlock, from offset: Int64) -> Bool {
        block.end > offset && block.offset < offset + Int64(blockSize) * Int64(configuration.blocksAhead + 1)
    }

    /// Requests the blocks from `offset` on that are neither read nor on their way, up to `blocksAhead` past the one
    /// holding `offset`.
    private func readAhead(from offset: Int64) throws(SMBSourceError) {
        guard let length else { return }
        var next = offset
        for _ in 0...configuration.blocksAhead {
            if let block = blocks.first(where: { ($0.state == .filled || $0.state == .reading) && $0.requests(next) }) {
                // A filled block short of its request ends the file.
                guard block.state == .reading || block.end == block.offset + Int64(block.requested) else { return }
                next = block.offset + Int64(block.requested)
                continue
            }
            guard next < length, let block = reusableBlock(from: offset) else { return }
            let count = Int(min(Int64(blockSize), length - next))
            try connected().read(into: block, count: count, at: next)
            next += Int64(count)
        }
    }

    /// A block free to read into: one not filled, or else the filled one farthest from `offset` of those neither behind
    /// it by a block nor among the blocks reads from it want.
    private func reusableBlock(from offset: Int64) -> SMBBlock? {
        if let block = blocks.first(where: { $0.state == .free || $0.state == .failed }) { return block }
        let behind = offset - Int64(blockSize)
        let ahead = offset + Int64(blockSize) * Int64(configuration.blocksAhead + 1)
        var farthest: SMBBlock?
        for block in blocks where block.state == .filled && (block.end <= behind || block.offset >= ahead) {
            if farthest.map({ abs(block.offset - offset) > abs($0.offset - offset) }) ?? true { farthest = block }
        }
        return farthest
    }

    /// Replaces the connection after `failure` once a delay passes, or throws it if it is not transient or retries ran
    /// out.
    private func reconnect(after failure: SMBSourceError, retries: inout Int) throws(SMBSourceError) {
        var failure = failure
        while true {
            // Its requests in flight fail now; filled blocks stay.
            connection = nil
            for block in blocks where block.state != .filled { block.state = .free }
            guard failure.isTransient, retries < configuration.maximumRetries else { throw failure }
            retries += 1
            let delay = min(configuration.retryDelay * Double(1 << (retries - 1)), configuration.maximumRetryDelay)
            log.publish(.default, "\(location.host): \(failure); retry \(retries) in \(delay) s")
            cancellation.wait(seconds: delay)
            try checkCancelled()
            do {
                connection = try makeConnection()
                return
            } catch {
                failure = error
            }
        }
    }
}

/// A buffer an `SMBSource` reads a span of the file into, reused for one span after another.
final class SMBBlock {
    enum State {
        case free
        /// A request is in flight.
        case reading
        /// A request is in flight whose bytes no read wants; free once it completes.
        case abandoned
        /// `count` bytes from `offset` are in `bytes`.
        case filled
        /// The request failed with `status`.
        case failed
    }

    let bytes: UnsafeMutableRawPointer
    private(set) var offset: Int64 = 0
    /// Bytes the request asked for.
    private(set) var requested = 0
    /// Bytes it delivered.
    private(set) var count = 0
    /// The callback's negated errno once `failed`.
    private(set) var status: Int32 = 0
    var state = State.free

    init(capacity: Int) {
        bytes = .allocate(byteCount: capacity, alignment: 16)
    }

    deinit {
        bytes.deallocate()
    }

    var end: Int64 { offset + Int64(state == .filled ? count : requested) }

    /// `offset` is within what the request asked for.
    func requests(_ offset: Int64) -> Bool {
        offset >= self.offset && offset < self.offset + Int64(requested)
    }

    func start(at offset: Int64, count: Int) {
        self.offset = offset
        requested = count
        self.count = 0
        state = .reading
    }

    /// The callback's `status`: the count read, or a negated errno.
    func complete(status: Int32) {
        if state == .abandoned {
            state = .free
        } else if status >= 0 {
            count = Int(status)
            state = .filled
        } else {
            self.status = status
            state = .failed
        }
    }

    /// Copies from `offset`, which is in `offset..<end`, to the end of the block at most.
    func copy(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) -> Int {
        let start = Int(offset - self.offset)
        let count = min(count - start, buffer.count)
        buffer.baseAddress.unsafelyUnwrapped.copyMemory(from: bytes + start, byteCount: count)
        return count
    }
}

/// libsmb2 resolves the host with a blocking `getaddrinfo`, which `cancel()` cannot end. Resolving it first on a thread
/// of its own can be abandoned, and libsmb2's lookup then answers from the system's cache.
enum SMBHostLookup {
    static func resolve(_ host: String, cancellation: PollLatch, timeout: Double) throws(SMBSourceError) {
        var address = in6_addr()
        if inet_pton(AF_INET, host, &address) == 1 || inet_pton(AF_INET6, host, &address) == 1 { return }
        let lookup = try Lookup()
        let thread = Thread { [lookup] in
            var hints = addrinfo()
            hints.ai_socktype = SOCK_STREAM
            var result: UnsafeMutablePointer<addrinfo>?
            let status = getaddrinfo(host, nil, &hints, &result)
            freeaddrinfo(result)
            lookup.status.store(status, ordering: .releasing)
            lookup.done.fire()
        }
        thread.name = "Flow.SMBHostLookup"
        thread.start()
        var descriptors = [
            pollfd(fd: cancellation.descriptor, events: Int16(POLLIN), revents: 0),
            pollfd(fd: lookup.done.descriptor, events: Int16(POLLIN), revents: 0),
        ]
        let deadline = ContinuousClock.now + .seconds(timeout)
        while !lookup.done.isFired {
            guard !cancellation.isFired else { throw .cancelled }
            let left = PollLatch.milliseconds(ContinuousClock.now.duration(to: deadline))
            guard left > 0 else { throw .failed(.ETIMEDOUT, "resolving \(host) took over \(timeout) s") }
            _ = poll(&descriptors, 2, left)
        }
        let status = lookup.status.load(ordering: .acquiring)
        guard status == 0 else { throw .failed(.EHOSTUNREACH, "cannot resolve \(host): \(String(cString: gai_strerror(status)))") }
    }

    private final class Lookup: Sendable {
        let done: PollLatch
        let status = Atomic<Int32>(0)

        init() throws(SMBSourceError) {
            done = try PollLatch()
        }
    }
}
