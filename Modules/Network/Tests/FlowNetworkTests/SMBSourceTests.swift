@testable import FlowNetwork
import Darwin
import FlowModuleAPI
import Foundation
import Synchronization
import Testing

/// `SMBSource` against a loopback server (`LoopbackSMBServer`, libsmb2's own), so no test needs the network.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct SMBSourceTests {
    static let body = HTTPSourceTests.body

    /// 64 KiB blocks, so a 1 MiB file spans many; retries without real delays.
    static let quick = {
        var configuration = SMBSource.Configuration()
        configuration.blockSize = 64 << 10
        configuration.retryDelay = 0.01
        configuration.maximumRetryDelay = 0.01
        return configuration
    }()

    func served(user: String? = nil, password: String? = nil, port: UInt16? = nil) throws -> LoopbackSMBServer {
        try LoopbackSMBServer(
            files: ["media.mp4": Self.body, "dir/clip.mkv": Data(Self.body.prefix(1000))],
            user: user,
            password: password,
            port: port
        )
    }

    func connected(_ url: URL, _ configuration: SMBSource.Configuration = quick) throws -> SMBSource {
        let source = try SMBSource(url: url, configuration: configuration)
        try source.connect()
        return source
    }

    func read(_ source: SMBSource, at offset: Int64, count: Int) throws -> Data {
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

    @Test func connectLearnsTheLengthAndReadsTheFile() throws {
        let server = try served()
        defer { server.stop() }
        let source = try connected(server.url())
        #expect(source.isSeekable)
        #expect(source.length == Int64(Self.body.count))
        #expect(try read(source, at: 0, count: Self.body.count) == Self.body)
        #expect(try read(source, at: Int64(Self.body.count), count: 16).isEmpty)
        // Each block once, in order.
        let blockSize = Self.quick.blockSize
        #expect(server.reads == (0..<Self.body.count / blockSize).map { .init(offset: Int64($0 * blockSize), count: blockSize) })
        // In a directory of the share.
        let nested = try connected(server.url("dir/clip.mkv"))
        #expect(try read(nested, at: 0, count: 2000) == Self.body.prefix(1000))
    }

    /// Steps back within a block and reads ahead within the blocks on their way read no network; a seek elsewhere asks
    /// for a block there.
    @Test func seeksReadBlocksOnlyWhereNoneIs() throws {
        let server = try served()
        defer { server.stop() }
        let source = try connected(server.url())
        #expect(try read(source, at: 0, count: 4096) == expected(at: 0, count: 4096))
        #expect(try read(source, at: 0, count: 4096) == expected(at: 0, count: 4096), "The probe's bytes again")
        #expect(try read(source, at: 150_000, count: 1000) == expected(at: 150_000, count: 1000), "Read ahead")
        #expect(server.reads.allSatisfy { $0.offset % Int64(Self.quick.blockSize) == 0 })
        #expect(server.reads.filter { $0.offset == 0 }.count == 1)

        #expect(try read(source, at: 900_000, count: 5000) == expected(at: 900_000, count: 5000))
        #expect(server.reads.contains { $0.offset == 900_000 })
        #expect(try read(source, at: 10, count: 100) == expected(at: 10, count: 100))
        #expect(try read(source, at: 1_000_000, count: 100_000) == expected(at: 1_000_000, count: 100_000), "Up to the end")
    }

    @Test func userAndPasswordLogOn() throws {
        let server = try served(user: "flow", password: "secret")
        defer { server.stop() }
        let source = try connected(server.url(user: "flow", password: "secret"))
        #expect(try read(source, at: 0, count: 1000) == expected(at: 0, count: 1000))
        let domain = try connected(#require(URL(string: "smb://WORKGROUP;flow:secret@127.0.0.1:\(server.port)/media/media.mp4")))
        #expect(domain.length == Int64(Self.body.count))
    }

    /// The error alert shows the system's words for each failure (docs/architecture/player-api.md#errors).
    @Test func failuresFailTheConnectWithTheSystemsWords() throws {
        let server = try served(user: "flow", password: "secret")
        defer { server.stop() }
        let cases: [(URL, POSIXErrorCode)] = try [
            (server.url(user: "flow", password: "wrong"), .EAUTH),
            (server.url(user: "flow", password: "secret").deletingLastPathComponent().appending(path: "missing.mp4"), .ENOENT),
            (#require(URL(string: "smb://flow:secret@127.0.0.1:\(server.port)/other/media.mp4")), .ENOENT),
        ]
        for (url, code) in cases {
            let error = #expect(throws: SMBSourceError.self) { try connected(url) }
            #expect(error?.code == code, "\(url)")
            #expect(error?.errorDescription == (POSIXError(code) as NSError).localizedFailureReason)
        }
    }

    @Test func unreachableServerFailsTheConnect() throws {
        let server = try served()
        let url = server.url()
        server.stop()
        let error = #expect(throws: SMBSourceError.self) { try connected(url) }
        #expect(error?.code == .ECONNREFUSED)
    }

    @Test func unknownHostFailsTheConnect() {
        let error = #expect(throws: SMBSourceError.self) { try connected(#require(URL(string: "smb://flow-test.invalid/media/media.mp4"))) }
        #expect(error?.code == .EHOSTUNREACH)
    }

    /// docs/architecture/engine.md#interruption: a cancel from another thread ends a connect the server never answers.
    @Test func cancelEndsAStalledConnect() throws {
        // Takes the connection into its backlog and never answers.
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(listener) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        try withUnsafeMutablePointer(to: &address) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                guard bind(listener, $0, length) == 0, listen(listener, 4) == 0, getsockname(listener, $0, &length) == 0 else {
                    throw POSIXError(.EADDRINUSE)
                }
            }
        }
        let source = try SMBSource(url: #require(URL(string: "smb://127.0.0.1:\(UInt16(bigEndian: address.sin_port))/media/media.mp4")))
        try cancelLater(source) {
            #expect(throws: SMBSourceError.cancelled) { try source.connect() }
        }
    }

    /// docs/architecture/engine.md#interruption: a cancel ends a read waiting on a stalled server, and every later read throws.
    @Test func cancelEndsAStalledRead() throws {
        let server = try served()
        defer { server.stop() }
        let source = try connected(server.url())
        server.update(.init(stallsReads: true))
        try cancelLater(source) {
            #expect(throws: SMBSourceError.cancelled) { try read(source, at: 900_000, count: 1000) }
        }
        server.release()
        #expect(throws: SMBSourceError.cancelled) { try read(source, at: 0, count: 10) }
    }

    /// A dropped connection reconnects and asks again for the blocks it lost; the bytes come out whole.
    @Test func droppedConnectionReconnects() throws {
        let server = try served()
        defer { server.stop() }
        server.update(.init(dropsAt: 300_000))
        let source = try connected(server.url())
        #expect(try read(source, at: 0, count: Self.body.count) == Self.body)
        let dropped = server.reads.filter { $0.offset >= 300_000 && $0.offset < 300_000 + Int64(Self.quick.blockSize) }
        #expect(dropped.count == 2, "\(server.reads)")
    }

    /// A server that went away and refuses connections for a while (restarting, a NAS waking) is retried after growing
    /// delays, resolving the host name each time, until it serves again.
    @Test func reconnectWaitsForARefusingServer() throws {
        let server = try served()
        var configuration = Self.quick
        configuration.retryDelay = 0.05
        configuration.maximumRetryDelay = 0.2
        let source = try connected(server.url(host: "localhost"), configuration)
        #expect(try read(source, at: 0, count: 1000) == expected(at: 0, count: 1000))
        server.stop()
        let restarted = Mutex<LoopbackSMBServer?>(nil)
        let restarter = Thread {
            Thread.sleep(forTimeInterval: 0.3)
            restarted.withLock { $0 = try? served(port: server.port) }
        }
        restarter.start()
        defer { restarted.withLock { $0?.stop() } }
        #expect(try read(source, at: 900_000, count: 5000) == expected(at: 900_000, count: 5000))
        let again = try #require(restarted.withLock { $0 })
        #expect(again.reads.contains { $0.offset == 900_000 })
    }

    /// docs/architecture/engine.md#interruption: a cancel ends the wait between reconnects.
    @Test func cancelEndsAReconnect() throws {
        let server = try served()
        var configuration = Self.quick
        configuration.retryDelay = 5
        configuration.maximumRetryDelay = 5
        let source = try connected(server.url(host: "localhost"), configuration)
        #expect(try read(source, at: 0, count: 1000) == expected(at: 0, count: 1000))
        server.stop()
        try cancelLater(source) {
            #expect(throws: SMBSourceError.cancelled) { try read(source, at: 900_000, count: 1000) }
        }
    }

    /// A server silent for `timeout` counts as lost; once reconnects run out, the read fails with the timeout.
    @Test func silentServerTimesOut() throws {
        let server = try served()
        defer { server.stop() }
        var configuration = Self.quick
        configuration.timeout = 0.3
        configuration.maximumRetries = 1
        let source = try connected(server.url(), configuration)
        server.update(.init(stallsReads: true))
        let started = ContinuousClock.now
        let error = #expect(throws: SMBSourceError.self) { try read(source, at: 0, count: 10) }
        server.release()
        #expect(error?.code == .ETIMEDOUT)
        #expect(ContinuousClock.now - started >= .milliseconds(600), "Once, then again after reconnecting")
    }

    struct LocationCase: Sendable {
        var url: String
        var location: SMBLocation?
    }

    @Test(arguments: [
        LocationCase(
            url: "smb://nas.local/Movies/Film%20One/a.mkv",
            location: SMBLocation(host: "nas.local", share: "Movies", path: "Film One/a.mkv")
        ),
        LocationCase(
            url: "smb://HOME;me:p%40ss@192.168.1.2:4450/media/a.mp4",
            location: SMBLocation(host: "192.168.1.2", port: 4450, share: "media", path: "a.mp4", domain: "HOME", user: "me", password: "p@ss")
        ),
        LocationCase(url: "smb://[fe80::1]/media/a.mp4", location: SMBLocation(host: "fe80::1", share: "media", path: "a.mp4")),
        LocationCase(url: "smb://nas.local/media", location: nil),
        LocationCase(url: "smb://nas.local/media/dir/", location: nil),
        LocationCase(url: "smb:///media/a.mp4", location: nil),
        LocationCase(url: "http://nas.local/media/a.mp4", location: nil),
    ])
    func parsesLocation(_ test: LocationCase) throws {
        #expect(try SMBLocation(#require(URL(string: test.url))) == test.location)
    }

    @Test func serverNamesPortAndIPv6() {
        #expect(SMBLocation(host: "nas.local", share: "s", path: "p").server == "nas.local")
        #expect(SMBLocation(host: "fe80::1", port: 4450, share: "s", path: "p").server == "[fe80::1]:4450")
    }

    @Test func factoryRefusesURLsWithoutAFile() {
        #expect(throws: SMBSourceError.invalidURL) { try SMBSourceFactory().open(#require(URL(string: "smb://nas.local/media"))) }
    }

    /// Runs `body` while another thread cancels `source` a moment after it starts; `body` must return within a second.
    private func cancelLater(_ source: SMBSource, during body: () throws -> Void) throws {
        let cancelledAt = Mutex<ContinuousClock.Instant?>(nil)
        let canceller = Thread {
            Thread.sleep(forTimeInterval: 0.1)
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
