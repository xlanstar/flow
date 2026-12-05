import FlowDiagnostics
import FlowModuleAPI
import Foundation
import os
import Synchronization

/// HTTP(S) and WebDAV `MediaSource` (docs/architecture/modules.md#network).
///
/// `connect()` asks for the body from byte 0 and waits for the response; reads then take it as it arrives. A read that
/// steps back past what is kept, or ahead past `maximumSkip`, cancels the request and asks for a range from there. A
/// transient failure (dropped connection, timeout, a busy server) reconnects where the read stands after a growing delay,
/// up to `maximumRetries` times without a byte in between. `cancel()` wakes a waiting `connect` or `read`, which throws.
// @unchecked: `isSeekable` and `length` are written only in `connect()`, before the core shares the source; the reader
// state (`connection`, `window`) belongs to the one thread reading at a time (the control plane in `connect`, then the
// Demux or thumbnail thread); `cancel()` touches only an atomic and the wakeup.
final class HTTPSource: MediaSource, @unchecked Sendable {
    struct Configuration: Sendable {
        /// Bytes downloaded ahead of the reader before the request is suspended.
        var highWater = 16 << 20
        /// Bytes left ahead at which it resumes.
        var lowWater = 12 << 20
        /// Bytes kept behind the read position, so probes and container headers that step back read no network.
        var retained = 256 << 10
        /// Distance ahead read through rather than asked for in a new request.
        var maximumSkip: Int64 = 512 << 10
        /// Reconnects in a row without a byte before a read fails.
        var maximumRetries = 5
        /// Delay before the first reconnect; doubles each time, up to `maximumRetryDelay`.
        var retryDelay = 0.5
        var maximumRetryDelay = 8.0
        /// Seconds a request may go without data before it fails.
        var timeout = 30.0
    }

    /// One request: its task and the response it delivers.
    private struct Connection {
        let task: URLSessionDataTask
        let stream: HTTPResponseStream
        /// `window` starts at the response's first byte.
        var isPlaced = false
    }

    /// What the reader found taking the next chunk.
    private enum Pull {
        case chunk
        /// Nothing yet; wait for the stream to leave this phase or deliver a chunk.
        case pending(HTTPResponseStream.Phase)
        case ended
        case failed(HTTPSourceError)
    }

    let url: URL
    private(set) var isSeekable = false
    private(set) var length: Int64?
    /// `url` as requests ask for it: HTTP(S), without the user and password, which answer the server's challenge.
    private let endpoint: URL
    private let credential: URLCredential?
    private let configuration: Configuration
    private let session: URLSession
    private let wakeup = SourceWakeup()
    private let cancelled = Atomic<Bool>(false)
    private var connection: Connection?
    private var window: ByteWindow

    /// Control plane; sends nothing until `connect()`.
    init(url: URL, configuration: Configuration = Configuration()) {
        self.url = url
        (endpoint, credential) = Self.endpoint(of: url)
        self.configuration = configuration
        let settings = URLSessionConfiguration.ephemeral
        settings.urlCache = nil
        settings.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        settings.timeoutIntervalForRequest = configuration.timeout
        let queue = OperationQueue()
        queue.name = "Flow.HTTP"
        queue.maxConcurrentOperationCount = 1
        // The Demux thread's QoS: it waits for these bytes.
        queue.qualityOfService = .userInitiated
        session = URLSession(configuration: settings, delegate: nil, delegateQueue: queue)
        window = ByteWindow(retained: configuration.retained)
    }

    deinit {
        connection?.task.cancel()
        session.invalidateAndCancel()
    }

    func connect() throws {
        var stream = request(from: 0)
        var retries = 0
        while true {
            try checkCancelled()
            let phase = stream.phase
            switch phase {
            case .waiting:
                wakeup.wait { isCancelled || stream.phase != phase }
            case .receiving, .finished:
                let head = stream.head.unsafelyUnwrapped
                length = head.length
                isSeekable = head.acceptsRanges && head.length != nil
                return
            case .failed:
                // Only a dropped connection is tried again: other failures, such as a refused connection or a wrong
                // host, are the user's to see at once.
                let failure = stream.failure ?? .cancelled
                guard failure.isDroppedConnection else {
                    close()
                    throw failure
                }
                try retry(after: failure, count: &retries)
                stream = request(from: 0)
            }
        }
    }

    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int {
        guard !buffer.isEmpty else { return 0 }
        var retries = 0
        while true {
            try checkCancelled()
            if let length, offset >= length { return 0 }
            if let count = window.copy(at: offset, into: buffer) { return count }
            if !canReach(offset) { request(from: offset) }
            switch pull() {
            case .chunk:
                retries = 0
            case .pending(let phase):
                guard let stream = connection?.stream else { continue }
                wakeup.wait { isCancelled || stream.hasChunk || stream.phase != phase }
            case .ended:
                // `offset` is at or past what the body held.
                guard let length, window.end < length else { return 0 }
                try retry(after: .truncated(at: window.end), count: &retries)
            case .failed(let failure):
                try retry(after: failure, count: &retries)
            }
        }
    }

    func cancel() {
        cancelled.store(true, ordering: .releasing)
        wakeup.signal()
    }

    // MARK: Reader

    private var isCancelled: Bool { cancelled.load(ordering: .acquiring) }

    private func checkCancelled() throws(HTTPSourceError) {
        guard isCancelled else { return }
        close()
        throw .cancelled
    }

    /// Reading on from where `window` ends reaches `offset`: it is ahead within `maximumSkip`, or the response could
    /// not start at it (a server ignoring `Range`), so reading through is the only way.
    private func canReach(_ offset: Int64) -> Bool {
        guard let connection, offset >= window.start else { return false }
        return !isSeekable || offset - window.end <= configuration.maximumSkip || offset <= connection.stream.requested
    }

    /// Cancels the request in progress and asks for the body from `offset`.
    @discardableResult
    private func request(from offset: Int64) -> HTTPResponseStream {
        close()
        var request = URLRequest(url: endpoint)
        request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        // Offsets count the bytes of the resource, not of a compressed transfer.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let stream = HTTPResponseStream(
            requested: offset,
            highWater: configuration.highWater,
            lowWater: configuration.lowWater,
            credential: credential,
            wakeup: wakeup
        )
        let task = session.dataTask(with: request)
        task.delegate = stream
        connection = Connection(task: task, stream: stream)
        window.reset(at: offset)
        task.resume()
        return stream
    }

    private func close() {
        connection?.task.cancel()
        connection = nil
    }

    /// WebDAV's `dav` and `davs` URLs read as HTTP and HTTPS; the URL's user and password become the credential.
    static func endpoint(of url: URL) -> (URL, URLCredential?) {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return (url, nil) }
        switch components.scheme?.lowercased() {
        case "dav": components.scheme = "http"
        case "davs": components.scheme = "https"
        default: break
        }
        let credential = components.user.map { URLCredential(user: $0, password: components.password ?? "", persistence: .forSession) }
        components.user = nil
        components.password = nil
        return (components.url ?? url, credential)
    }

    private func pull() -> Pull {
        guard var connection else { return .failed(.cancelled) }
        let stream = connection.stream
        // The phase first: chunks pushed before it are then all visible.
        let phase = stream.phase
        if !connection.isPlaced, let head = stream.head {
            window.reset(at: head.start)
            connection.isPlaced = true
            self.connection = connection
        }
        if let chunk = stream.takeChunk(resuming: connection.task) {
            window.append(chunk)
            return .chunk
        }
        switch phase {
        case .waiting, .receiving: return .pending(phase)
        case .finished: return .ended
        case .failed: return .failed(stream.failure ?? .cancelled)
        }
    }

    /// Reconnects after `failure` once a delay passes, or throws it if it is not transient or retries ran out.
    private func retry(after failure: HTTPSourceError, count retries: inout Int) throws {
        close()
        guard failure.isTransient, retries < configuration.maximumRetries else { throw failure }
        retries += 1
        let delay = min(configuration.retryDelay * Double(1 << (retries - 1)), configuration.maximumRetryDelay)
        log.publish(.default, "\(url.host() ?? ""): \(failure); retry \(retries) in \(delay) s")
        wakeup.wait(seconds: delay) { isCancelled }
    }
}

let log = FlowLog.logger(module: "FlowNetwork")

/// The bytes of the current response the reader took, from `start` to `end`; keeps `retained` bytes behind `end`.
struct ByteWindow {
    private var chunks: [Data] = []
    /// Index of the first chunk kept; earlier ones are emptied, then removed in batches.
    private var first = 0
    private(set) var start: Int64 = 0
    private(set) var end: Int64 = 0
    let retained: Int

    init(retained: Int) {
        self.retained = retained
        chunks.reserveCapacity(256)
    }

    /// Empty, at `offset`.
    mutating func reset(at offset: Int64) {
        chunks.removeAll(keepingCapacity: true)
        first = 0
        start = offset
        end = offset
    }

    mutating func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        chunks.append(chunk)
        end += Int64(chunk.count)
        while chunks.count - first > 1, end - start - Int64(chunks[first].count) >= retained {
            start += Int64(chunks[first].count)
            chunks[first] = Data()
            first += 1
        }
        if first >= 64, first * 2 >= chunks.count {
            chunks.removeFirst(first)
            first = 0
        }
    }

    /// Copies from `offset` on, across chunks; `nil` unless `start <= offset < end`.
    func copy(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) -> Int? {
        guard offset >= start, offset < end else { return nil }
        // Reads mostly go forward, so the chunk is near the end.
        var index = chunks.count - 1
        var chunkStart = end - Int64(chunks[index].count)
        while chunkStart > offset {
            index -= 1
            chunkStart -= Int64(chunks[index].count)
        }
        let bytes = buffer.bindMemory(to: UInt8.self)
        var copied = 0
        var skip = Int(offset - chunkStart)
        while copied < bytes.count, index < chunks.count {
            let chunk = chunks[index]
            let count = min(chunk.count - skip, bytes.count - copied)
            let from = chunk.startIndex + skip
            copied += chunk.copyBytes(to: UnsafeMutableBufferPointer(rebasing: bytes[copied..<copied + count]), from: from..<from + count)
            skip = 0
            index += 1
        }
        return copied
    }
}
