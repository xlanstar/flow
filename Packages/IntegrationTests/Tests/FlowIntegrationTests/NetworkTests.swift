import FlowComponents
import FlowController
import FlowEngine
import FlowMedia
import FlowModuleAPI
import FlowModuleHost
import FlowNetwork
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import Testing

/// HTTP and WebDAV playback end to end (PLAY-05): `FlowNetwork` against a loopback server, so no test needs the network.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct NetworkTests {
    func serving(_ fixture: String) throws -> LoopbackHTTPServer {
        try LoopbackHTTPServer(body: Fixtures.data(fixture))
    }

    func harness() -> Harness {
        Harness(modules: [ModuleEntry(NetworkModule.self)])
    }

    func load(_ harness: Harness, _ url: URL, paused: Bool = false) async throws {
        try await harness.session.attach(PresentationSurface(NSObject()))
        try await harness.player.execute(.load, LoadRequest(url, paused: paused))
    }

    var failures: (Harness) -> [PlayerEvent] {
        { $0.events.filter { if case .endFile = $0 { true } else { false } } }
    }

    @Test func playsAndSeeksOverHTTP() async throws {
        let server = try serving("h264-aac.mp4")
        defer { server.stop() }
        let harness = harness()
        try await load(harness, server.url("h264-aac.mp4"))
        #expect(harness.session.activeComponents.mediaSource == "http")
        #expect(harness.player.value(of: .playbackPath) == server.url("h264-aac.mp4").absoluteString)
        #expect(harness.player.value(of: .playbackDuration) == MediaTime(seconds: 2))
        #expect(harness.player.value(of: .playbackSeekable))
        #expect(await harness.wait { harness.session.state == .playing && harness.position > 0.3 })

        let generation = harness.rendered.last?.generation
        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 1.5), mode: .exact))
        #expect(await harness.waitForRestart(after: generation))
        let seekGeneration = try #require(harness.rendered.last?.generation)
        #expect(harness.rendered.first { $0.generation == seekGeneration }?.pts == MediaTime(seconds: 1.5))
        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 0.2), mode: .exact))
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(harness.events.last == .endFile(.endOfFile))
        #expect(harness.rendered.last?.pts == MediaTime(value: 59, timescale: 30))
        await harness.session.shutdown()
    }

    /// WebDAV: a `dav` URL plays as HTTP, its user and password answering the server's challenge.
    @Test func playsOverWebDAVWithCredentials() async throws {
        let server = try serving("h264-aac.mp4")
        defer { server.stop() }
        var behavior = LoopbackHTTPServer.Behavior()
        behavior.credentials = "flow:secret"
        server.update(behavior)
        let harness = harness()
        let url = try #require(URL(string: "dav://flow:secret@127.0.0.1:\(server.port)/h264-aac.mp4"))
        try await load(harness, url)
        #expect(harness.session.activeComponents.mediaSource == "webdav")
        #expect(harness.player.value(of: .playbackSeekable))
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(harness.events.last == .endFile(.endOfFile))
        #expect(harness.rendered.last?.pts == MediaTime(value: 59, timescale: 30))
        await harness.session.shutdown()
    }

    /// docs/architecture/engine.md#state-machine-and-seeking: without range requests the position cannot change; playback still runs
    /// to the end.
    @Test func serverWithoutRangesIsUnseekable() async throws {
        let server = try serving("h264-aac.mp4")
        defer { server.stop() }
        var behavior = LoopbackHTTPServer.Behavior()
        behavior.acceptsRanges = false
        server.update(behavior)
        let harness = harness()
        try await load(harness, server.url("h264-aac.mp4"))
        #expect(await harness.wait { harness.session.state == .playing && harness.position > 0.2 })
        #expect(!harness.player.value(of: .playbackSeekable))
        #expect(harness.player.value(of: .playbackDuration) == MediaTime(seconds: 2))
        await #expect(throws: PlayerError(.notSeekable)) {
            try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 1.5)))
        }
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(harness.events.last == .endFile(.endOfFile))
        await harness.session.shutdown()
    }

    /// A network underrun: playback waits for the server, neither ending nor failing, and plays on once data comes.
    @Test func underrunWaitsForTheServer() async throws {
        let data = try Fixtures.data("h264-aac.mp4")
        let server = try LoopbackHTTPServer(body: data)
        defer { server.stop() }
        var behavior = LoopbackHTTPServer.Behavior()
        behavior.pausesAt = Int64(data.count / 2)
        server.update(behavior)
        let harness = harness()
        try await load(harness, server.url("h264-aac.mp4"))
        #expect(await harness.wait { harness.session.state == .playing && harness.position > 0.2 })

        // Stalled: the position stops short of the end and stays there.
        var last = harness.position
        var since = ContinuousClock.now
        #expect(await harness.wait {
            if harness.position != last {
                last = harness.position
                since = .now
            }
            return ContinuousClock.now - since > .milliseconds(300)
        })
        let stalled = harness.position
        let frames = harness.rendered.count
        try await Task.sleep(for: .milliseconds(1000))
        #expect(harness.session.state == .playing)
        #expect(failures(harness).isEmpty, "Neither the end nor an error: \(harness.events)")
        #expect(stalled < 1.5)
        #expect(harness.position == stalled)
        #expect(harness.rendered.count == frames)

        server.release()
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(harness.events.last == .endFile(.endOfFile))
        #expect(harness.rendered.last?.pts == MediaTime(value: 59, timescale: 30))
        let shown = Set(harness.rendered.map { $0.pts.converted(to: 30).value })
        let missing = (0..<60).filter { !shown.contains($0) }
        #expect(shown.count + harness.skipped >= 58, "Loses nothing: \(missing), \(harness.skipped) skipped")
        let next = try #require(shown.filter { Double($0) / 30 > stalled }.min())
        #expect(Double(next) / 30 - stalled < 0.15, "Picks up where it stalled, at \(stalled) s: \(missing)")
        #expect(server.requests.count == 1, "Waited on the same request")
        await harness.session.shutdown()
    }

    /// docs/architecture/engine.md#interruption: a stop cancels a load whose server never answers.
    @Test func stopCancelsALoadStalledConnecting() async throws {
        let server = try serving("h264-aac.mp4")
        defer { server.stop() }
        var behavior = LoopbackHTTPServer.Behavior()
        behavior.stallsBeforeResponse = true
        server.update(behavior)
        let harness = harness()
        try await harness.session.attach(PresentationSurface(NSObject()))
        let url = server.url("h264-aac.mp4")
        let load = Task { try await harness.player.execute(.load, LoadRequest(url)) }
        try #require(await harness.wait { !server.requests.isEmpty })

        let stopped = ContinuousClock.now
        try await harness.player.execute(.stop)
        await #expect(throws: CancellationError.self) { try await load.value }
        #expect(ContinuousClock.now - stopped < .seconds(2))
        #expect(harness.session.state == .idle)
        await harness.session.shutdown()
    }

    /// docs/architecture/engine.md#interruption: unloading cancels a thumbnail source whose server never answers.
    @Test func unloadCancelsAThumbnailStalledConnecting() async throws {
        let server = try serving("h264-aac.mp4")
        defer { server.stop() }
        let harness = harness()
        let owner = RegistrationOwner(id: "images")
        harness.store.add(owner)
        try harness.store.makeRegistrar(owner: owner).register(MockImageRuntime())
        try await load(harness, server.url("h264-aac.mp4"), paused: true)
        #expect(await harness.wait { harness.session.state == .ready })
        var behavior = LoopbackHTTPServer.Behavior()
        behavior.stallsBeforeResponse = true
        server.update(behavior)
        let requests = server.requests.count

        let thumbnail = Task { try await harness.player.thumbnail(at: MediaTime(seconds: 1), maxSize: PixelSize(width: 32, height: 32)) }
        try #require(await harness.wait { server.requests.count > requests })
        let stopped = ContinuousClock.now
        try await harness.player.execute(.stop)
        #expect(await (try? thumbnail.value) == nil)
        #expect(ContinuousClock.now - stopped < .seconds(2))
        await harness.session.shutdown()
    }

    /// docs/architecture/player-api.md#errors: the error says what the server answered, in the system's words.
    @Test func serverErrorReachesTheUser() async throws {
        let server = try serving("h264-aac.mp4")
        defer { server.stop() }
        var behavior = LoopbackHTTPServer.Behavior()
        behavior.status = 404
        server.update(behavior)
        let harness = harness()
        try await harness.session.attach(PresentationSurface(NSObject()))
        let error = await #expect(throws: PlayerError.self) {
            try await harness.player.execute(.load, LoadRequest(server.url("h264-aac.mp4")))
        }
        #expect(error?.code == .cannotOpen)
        #expect(error?.detail.hasSuffix("http: HTTP 404") == true)
        #expect(error?.failureReason?.contains("404") == true)
        await harness.session.shutdown()
    }
}
