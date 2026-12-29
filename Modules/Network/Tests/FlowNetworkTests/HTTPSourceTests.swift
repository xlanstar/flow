@testable import FlowNetwork
import FlowModuleAPI
import FlowTestSupport
import Foundation
import Synchronization
import Testing

/// `HTTPSource` against a loopback server (`LoopbackHTTPServer`), so no test needs the network.
@Suite(.timeLimit(.minutes(1)))
struct HTTPSourceTests {
    /// 1 MiB of a pattern that differs at every offset a read could start from.
    static let body = Data((0..<(1 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) })

    /// Retries without real delays.
    static let quick = {
        var configuration = HTTPSource.Configuration()
        configuration.retryDelay = 0.01
        configuration.maximumRetryDelay = 0.01
        return configuration
    }()

    func connected(_ server: LoopbackHTTPServer, _ configuration: HTTPSource.Configuration = quick) throws -> HTTPSource {
        let source = HTTPSource(url: server.url(), configuration: configuration)
        try source.connect()
        return source
    }

    func read(_ source: HTTPSource, at offset: Int64, count: Int) throws -> Data {
        var data = Data(count: count)
        var filled = 0
        while filled < count {
            let read = try data.withUnsafeMutableBytes { bytes in
                try source.read(into: UnsafeMutableRawBufferPointer(rebasing: bytes[filled...]), at: offset + Int64(filled))
            }
            guard read > 0 else { break }
            filled += read
        }
        return data.prefix(filled)
    }

    func expected(at offset: Int64, count: Int) -> Data {
        Self.body[Int(offset)..<min(Int(offset) + count, Self.body.count)]
    }

    @Test func connectLearnsTheLengthAndReadsTheBody() throws {
        let server = try LoopbackHTTPServer(body: Self.body)
        defer { server.stop() }
        let source = try connected(server)
        #expect(source.isSeekable)
        #expect(source.length == Int64(Self.body.count))
        #expect(try read(source, at: 0, count: Self.body.count) == Self.body)
        #expect(try read(source, at: Int64(Self.body.count), count: 16).isEmpty)
        #expect(server.requests == [LoopbackHTTPServer.Request(path: "/media.mp4", rangeStart: 0)])
    }

    /// Seeks far away ask for a range; short steps back and ahead read what is kept or on its way. The server pauses
    /// first, so the source cannot have taken the whole body in one chunk.
    @Test func seeksAskForRangesOnlyWhenFar() throws {
        let server = try LoopbackHTTPServer(body: Self.body)
        defer { server.stop() }
        var behavior = LoopbackHTTPServer.Behavior()
        behavior.pausesAt = 200_000
        server.update(behavior)
        let source = try connected(server)
        #expect(try read(source, at: 0, count: 4096) == expected(at: 0, count: 4096))
        #expect(try read(source, at: 0, count: 4096) == expected(at: 0, count: 4096), "The probe's bytes again")
        #expect(try read(source, at: 100_000, count: 1000) == expected(at: 100_000, count: 1000), "Read through")
        #expect(server.requests.count == 1)

        server.release()
        #expect(try read(source, at: 900_000, count: 5000) == expected(at: 900_000, count: 5000))
        #expect(try read(source, at: 10, count: 100) == expected(at: 10, count: 100))
        #expect(server.requests.map(\.rangeStart) == [0, 900_000, 10])
    }

    /// Without range support the source is not seekable, but reads ahead still arrive by reading through.
    @Test func serverWithoutRanges() throws {
        let server = try LoopbackHTTPServer(body: Self.body)
        defer { server.stop() }
        var behavior = LoopbackHTTPServer.Behavior()
        behavior.acceptsRanges = false
        server.update(behavior)
        let source = try connected(server)
        #expect(!source.isSeekable)
        #expect(source.length == Int64(Self.body.count))
        #expect(try read(source, at: 800_000, count: 1000) == expected(at: 800_000, count: 1000))
        #expect(try read(source, at: 5, count: 1000) == expected(at: 5, count: 1000), "From the start again")
    }

    @Test func statusFailsTheConnectWithTheSystemsWords() throws {
        let server = try LoopbackHTTPServer(body: Self.body)
        defer { server.stop() }
        var behavior = LoopbackHTTPServer.Behavior()
        behavior.status = 404
        server.update(behavior)
        let error = #expect(throws: HTTPSourceError.status(404)) { try connected(server) }
        let reason = HTTPURLResponse.localizedString(forStatusCode: 404)
        #expect(error?.errorDescription?.lowercased() == "\(reason) (HTTP 404)".lowercased())
    }

    /// The URL's user and password answer the server's challenge; without them, or wrong, the 401 fails the connect.
    @Test func credentialsFromTheURLAnswerTheChallenge() throws {
        let server = try LoopbackHTTPServer(body: Self.body)
        defer { server.stop() }
        var behavior = LoopbackHTTPServer.Behavior()
        behavior.credentials = "flow:p@ss"
        server.update(behavior)
        let url = try #require(URL(string: "http://flow:p%40ss@127.0.0.1:\(server.port)/media.mp4"))
        let source = HTTPSource(url: url, configuration: Self.quick)
        try source.connect()
        #expect(source.url == url)
        #expect(try read(source, at: 500_000, count: 1000) == expected(at: 500_000, count: 1000))
        #expect(server.requests.last?.credentials == "flow:p@ss")

        #expect(throws: HTTPSourceError.status(401)) { try connected(server) }
        let wrong = try #require(URL(string: "http://flow:wrong@127.0.0.1:\(server.port)/media.mp4"))
        #expect(throws: HTTPSourceError.status(401)) { try HTTPSource(url: wrong, configuration: Self.quick).connect() }
    }

    /// WebDAV: `dav` reads as `http`, and the source keeps the URL it was opened with.
    @Test func webDAVReadsAsHTTP() throws {
        let server = try LoopbackHTTPServer(body: Self.body)
        defer { server.stop() }
        let url = try #require(URL(string: "dav://127.0.0.1:\(server.port)/media.mp4"))
        let source = try WebDAVSourceFactory(configuration: Self.quick).open(url)
        try source.connect()
        #expect(source.url == url)
        #expect(source.length == Int64(Self.body.count))
        #expect(server.requests.map(\.path) == ["/media.mp4"])
    }

    struct EndpointCase: Sendable {
        var url: String
        var endpoint: String
        /// `user:password`.
        var credential: String?
    }

    @Test(arguments: [
        EndpointCase(url: "dav://nas.local/a.mkv", endpoint: "http://nas.local/a.mkv"),
        EndpointCase(url: "DAVS://me:p%40ss@nas.local:8443/d/a.mkv", endpoint: "https://nas.local:8443/d/a.mkv", credential: "me:p@ss"),
        EndpointCase(url: "https://cdn.example/a.mp4", endpoint: "https://cdn.example/a.mp4"),
    ])
    func endpointIsHTTPWithoutTheCredential(_ test: EndpointCase) throws {
        let (endpoint, credential) = try HTTPSource.endpoint(of: #require(URL(string: test.url)))
        #expect(endpoint.absoluteString == test.endpoint)
        #expect(credential.map { "\($0.user ?? ""):\($0.password ?? "")" } == test.credential)
    }

    @Test func unreachableServerFailsTheConnect() throws {
        let server = try LoopbackHTTPServer(body: Self.body)
        let url = server.url()
        server.stop()
        // The port may linger in TIME_WAIT or be taken again; either way nothing answers this server's request.
        Thread.sleep(forTimeInterval: 0.05)
        let source = HTTPSource(url: url, configuration: Self.quick)
        let error = #expect(throws: HTTPSourceError.self) { try source.connect() }
        guard case .transport(let failure) = error else { return }
        #expect(error?.errorDescription == failure.localizedDescription)
    }

    /// docs/architecture/engine.md#interruption: a cancel from another thread ends a connect the server never answers.
    @Test func cancelEndsAStalledConnect() throws {
        let server = try LoopbackHTTPServer(body: Self.body)
        defer { server.stop() }
        var behavior = LoopbackHTTPServer.Behavior()
        behavior.stallsBeforeResponse = true
        server.update(behavior)
        let source = HTTPSource(url: server.url(), configuration: Self.quick)
        try cancelLater(source, once: { !server.requests.isEmpty }, during: {
            #expect(throws: HTTPSourceError.cancelled) { try source.connect() }
        })
    }

    /// docs/architecture/engine.md#interruption: a cancel ends a read waiting on a stalled body, and every later read throws.
    @Test func cancelEndsAStalledRead() throws {
        let server = try LoopbackHTTPServer(body: Self.body)
        defer { server.stop() }
        var behavior = LoopbackHTTPServer.Behavior()
        behavior.pausesAt = 1000
        server.update(behavior)
        let source = try connected(server)
        #expect(try read(source, at: 0, count: 1000) == expected(at: 0, count: 1000))
        try cancelLater(source, once: { true }, during: {
            #expect(throws: HTTPSourceError.cancelled) { try read(source, at: 1000, count: 10) }
        })
        server.release()
        #expect(throws: HTTPSourceError.cancelled) { try read(source, at: 0, count: 10) }
    }

    /// An underrun: the read waits for the server, and goes on once data comes.
    @Test func readWaitsForAPausedServer() throws {
        let server = try LoopbackHTTPServer(body: Self.body)
        defer { server.stop() }
        var behavior = LoopbackHTTPServer.Behavior()
        behavior.pausesAt = 300_000
        server.update(behavior)
        let source = try connected(server)
        let release = Thread {
            Thread.sleep(forTimeInterval: 0.3)
            server.release()
        }
        release.start()
        let started = ContinuousClock.now
        #expect(try read(source, at: 0, count: Self.body.count) == Self.body)
        #expect(ContinuousClock.now - started >= .milliseconds(250))
        #expect(server.requests.count == 1, "Waited, not reconnected")
    }

    /// A dropped connection reconnects where the read stands, also one dropped before the connect saw the response;
    /// the bytes come out whole.
    @Test(arguments: [0, 500_000] as [Int64])
    func droppedConnectionReconnects(at offset: Int64) throws {
        let server = try LoopbackHTTPServer(body: Self.body)
        defer { server.stop() }
        var behavior = LoopbackHTTPServer.Behavior()
        behavior.dropsAt = offset
        server.update(behavior)
        let source = try connected(server)
        #expect(try read(source, at: 0, count: Self.body.count) == Self.body)
        // From where the reader was: URLSession may drop bytes it held when the connection fails.
        let ranges = server.requests.compactMap(\.rangeStart)
        #expect(ranges.count == 2)
        #expect(ranges.last.map { $0 <= offset } == true, "\(ranges)")
    }

    /// A server that keeps failing ends the read after `maximumRetries`, with its error.
    @Test func retriesRunOut() throws {
        let server = try LoopbackHTTPServer(body: Self.body)
        defer { server.stop() }
        var behavior = LoopbackHTTPServer.Behavior()
        behavior.pausesAt = 200_000
        server.update(behavior)
        let source = try connected(server)
        #expect(try read(source, at: 0, count: 10) == expected(at: 0, count: 10))
        behavior.status = 503
        server.update(behavior)
        #expect(throws: HTTPSourceError.status(503)) { try read(source, at: 900_000, count: 10) }
        #expect(server.requests.count == 2 + Self.quick.maximumRetries)
    }

    /// `task` comes to `state`: URLSession applies `resume` and `suspend` on its own queue, so right after both a
    /// suspended task shows as running for a moment.
    private func settles(_ task: URLSessionTask, _ state: URLSessionTask.State) -> Bool {
        let deadline = ContinuousClock.now + .seconds(2)
        while task.state != state {
            guard ContinuousClock.now < deadline else { return false }
            Thread.sleep(forTimeInterval: 0.001)
        }
        return true
    }

    /// A backlog past the high water suspends the request until the reader takes it below the low water.
    @Test func backlogSuspendsTheRequest() throws {
        let server = try LoopbackHTTPServer(body: Self.body)
        defer { server.stop() }
        var behavior = LoopbackHTTPServer.Behavior()
        behavior.stallsBeforeResponse = true
        server.update(behavior)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: server.url())
        task.resume()
        let stream = HTTPResponseStream(requested: 0, highWater: 100, lowWater: 50, wakeup: SourceWakeup())
        let response = try #require(HTTPURLResponse(url: server.url(), statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:]))
        stream.urlSession(session, dataTask: task, didReceive: response) { #expect($0 == .allow) }
        stream.urlSession(session, dataTask: task, didReceive: Data(count: 60))
        #expect(settles(task, .running))
        stream.urlSession(session, dataTask: task, didReceive: Data(count: 60))
        #expect(settles(task, .suspended))
        #expect(stream.takeChunk(resuming: task)?.count == 60)
        #expect(settles(task, .suspended), "60 bytes left, not below 50")
        #expect(stream.takeChunk(resuming: task)?.count == 60)
        #expect(settles(task, .running))

        // Small chunks: three quarters of the ring suspends it before the bytes reach the high water.
        let chunks = HTTPResponseStream.chunkCapacity * 3 / 4
        let small = HTTPResponseStream(requested: 0, highWater: 1 << 30, lowWater: 1 << 29, wakeup: SourceWakeup())
        small.urlSession(session, dataTask: task, didReceive: response) { _ in }
        for _ in 0..<chunks - 1 { small.urlSession(session, dataTask: task, didReceive: Data(count: 1)) }
        #expect(settles(task, .running))
        small.urlSession(session, dataTask: task, didReceive: Data(count: 1))
        #expect(settles(task, .suspended))
        for _ in 0..<chunks - HTTPResponseStream.chunkCapacity / 2 { _ = small.takeChunk(resuming: task) }
        #expect(settles(task, .suspended), "Half the ring still waits")
        _ = small.takeChunk(resuming: task)
        #expect(settles(task, .running))
    }

    struct RangeCase: Sendable {
        var header: String
        /// `nil`: not a byte range.
        var start: Int64?
        var length: Int64?
    }

    @Test(arguments: [
        RangeCase(header: "bytes 0-99/1000", start: 0, length: 1000),
        RangeCase(header: "bytes 500-999/*", start: 500, length: nil),
        RangeCase(header: "bytes */1000", start: 1000, length: 1000),
        RangeCase(header: "items 0-1/2", start: nil, length: nil),
        RangeCase(header: "bytes 0-99/x", start: nil, length: nil),
    ])
    func parsesContentRange(_ range: RangeCase) {
        let parsed = ContentRange(range.header)
        #expect(parsed?.start == range.start)
        #expect(parsed?.length == range.length)
    }

    @MainActor
    @Test func moduleRegistersNetworkSchemes() throws {
        let registrar = RecordingComponentRegistrar()
        try NetworkModule().activate(registrar.context)
        #expect(registrar.mediaSources.map(\.schemes) == [["http", "https"], ["dav", "davs"], ["smb"]])
    }

    /// Runs `body` while another thread cancels `source` once `ready` holds; `body` must return within a second of it.
    private func cancelLater(_ source: HTTPSource, once ready: @escaping @Sendable () -> Bool, during body: () throws -> Void) throws {
        let cancelledAt = Mutex<ContinuousClock.Instant?>(nil)
        let canceller = Thread {
            while !ready() { Thread.sleep(forTimeInterval: 0.005) }
            Thread.sleep(forTimeInterval: 0.05)
            cancelledAt.withLock { $0 = .now }
            source.cancel()
        }
        canceller.start()
        try body()
        let returned = ContinuousClock.now
        let cancelled = try #require(cancelledAt.withLock { $0 })
        #expect(returned - cancelled < .seconds(1))
    }
}
