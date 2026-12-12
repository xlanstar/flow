@testable import FlowVapourSynth
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import Foundation
import Testing

struct MPVFilterTests {
    @Test func parsesSVPsFilter() throws {
        let filter = try #require(MPVIPC.Filter("@svp:vapoursynth=/Users/a/Library/Application Support/SVP4/scripts/1a2b.py:4:25"))
        #expect(filter.label == "svp")
        #expect(filter.file == "/Users/a/Library/Application Support/SVP4/scripts/1a2b.py")
        #expect(filter.spec == "vapoursynth=/Users/a/Library/Application Support/SVP4/scripts/1a2b.py:4:25")
        let params = filter.json["params"] as? [String: String]
        #expect(params == ["file": filter.file, "buffered-frames": "4", "concurrent-frames": "25"])
        #expect(filter.json["label"] as? String == "svp")
        #expect(MPVIPC.Filter("vapoursynth=/a.py")?.label == nil)
        #expect(MPVIPC.Filter("@x:lavfi=[yadif]") == nil)
    }
}

struct MPVFormatTests {
    @Test func describesVideoAsMPVDoes() {
        var format = VideoFormat(codec: .hevc, bitDepth: 10, chromaFormat: .yuv420, chromaBitDepth: nil, size: PixelSize(width: 1440, height: 1080))
        format.geometry = FrameGeometry(pixelAspectRatio: PixelAspectRatio(4, 3))
        format.color = ColorInfo(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL, range: .limited)
        let params = MPVFormat.videoParams(format)
        #expect(params["pixelformat"] as? String == "yuv420p10")
        #expect(params["w"] as? Int == 1440)
        #expect(params["par"] as? Double == 4.0 / 3)
        #expect(params["colormatrix"] as? String == "bt.2020-ncl")
        #expect(params["primaries"] as? String == "bt.2020")
        #expect(params["gamma"] as? String == "pq")
        #expect(params["colorlevels"] as? String == "limited")
        #expect(MPVFormat.codecName(.hevc).contains("HEVC"))
        #expect(MPVFormat.codecName(CodecID("theora")) == "theora")
    }

    @Test func namesPixelFormats() {
        func name(_ chroma: ChromaFormat?, _ depth: Int) -> String? {
            MPVFormat.pixelFormat(VideoFormat(codec: .h264, bitDepth: depth, chromaFormat: chroma, chromaBitDepth: nil, size: PixelSize(width: 2, height: 2)))
        }
        #expect(name(.yuv420, 8) == "yuv420p")
        #expect(name(.yuv422, 10) == "yuv422p10")
        #expect(name(.yuv444, 12) == "yuv444p12")
        #expect(name(.monochrome, 8) == "gray")
        #expect(name(nil, 8) == nil)
    }
}

struct SVPScriptsTests {
    @Test func takesOnlyScriptsInSVPsFolder() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "svp-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let scripts = SVPScripts(directory: directory)
        try "video_in.set_output()".write(to: directory.appending(path: "1a2b.py"), atomically: true, encoding: .utf8)

        #expect(throws: VapourSynthError.svpScriptNotAdded("1a2b.py")) { try scripts.script(named: "1a2b.py") }
        #expect(scripts.add(path: directory.appending(path: "1a2b.py").path) == "1a2b.py")
        #expect(try scripts.script(named: "1a2b.py").source == "video_in.set_output()")
        #expect(scripts.names == ["1a2b.py"])

        #expect(scripts.add(path: directory.appending(path: "sub/1a2b.py").path) == nil)
        #expect(scripts.add(path: directory.appending(path: "../1a2b.py").path) == nil)
        #expect(scripts.add(path: directory.appending(path: "a.vpy").path) == nil)
        #expect(scripts.add(path: "/tmp/1a2b.py") == nil)
    }

    @Test func typeMakesNodesOfAddedScripts() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "svp-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try "video_in.set_output()".write(to: directory.appending(path: "1a2b.py"), atomically: true, encoding: .utf8)
        let scripts = SVPScripts(directory: directory)
        let type = SVPScriptType(scripts: scripts)
        #expect(type.parameterProblem == nil)
        #expect(!type.isAddable, "SVP writes its entry")
        #expect(throws: VapourSynthError.noScript) { try type.make(["script": .string("")]) }
        #expect(throws: VapourSynthError.svpScriptNotAdded("1a2b.py")) { try type.make(["script": .string("1a2b.py")]) }
        _ = scripts.add(path: directory.appending(path: "1a2b.py").path)
        #expect(type.files(for: "script") == ["1a2b.py"])
        let node = try #require(type.make(["script": .string("1a2b.py")]).first as? any VapourSynthFilterNode)
        #expect(node.descriptor.id == "vapoursynth.svp")
        #expect(node.script.name == "1a2b.py")
    }
}

/// The socket as SVP Manager uses it, against a player that keeps values.
@MainActor
@Suite(.serialized)
final class MPVIPCTests {
    let directory: URL
    let socketPath: String
    let player = SettingPlayer()
    let scripts: SVPScripts
    var ipc: MPVIPC

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "svp-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try "video_in.set_output()".write(to: directory.appending(path: "1a2b.py"), atomically: true, encoding: .utf8)
        socketPath = directory.appending(path: "mpv.sock").path(percentEncoded: false)
        scripts = SVPScripts(directory: directory)
        ipc = MPVIPC(player: player, scripts: scripts, filterGrace: .milliseconds(100))
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    func started(_ paths: [String]? = nil) async throws -> String? {
        var bound: String??
        ipc.start(paths: paths ?? [socketPath]) { bound = $0 }
        try await waitUntil { bound != nil }
        return bound.flatMap(\.self)
    }

    func connected() async throws -> MPVTestClient {
        #expect(try await started() == socketPath)
        return try MPVTestClient(path: socketPath)
    }

    @Test func answersSVPsHandshake() async throws {
        player.set(.playbackPath, to: "/movies/a.mkv")
        player.set(.playbackDuration, to: MediaTime(seconds: 60))
        var format = VideoFormat(codec: .h264, bitDepth: 8, chromaFormat: .yuv420, chromaBitDepth: nil, size: PixelSize(width: 1920, height: 1080))
        format.frameRate = FrameRate(24_000, 1001)
        player.statistics = PlayerStatistics(video: PlayerStatistics.Video(source: format, pixelFormat: "nv12", isNativeLayout: true))
        let client = try await connected()
        defer { ipc.stop() }

        #expect(try await client.request(["get_property", "path"], id: 2)["data"] as? String == "/movies/a.mkv")
        let version = try await client.request(["get_property", "mpv-version"], id: 3)["data"] as? String
        #expect(version?.hasPrefix("mpv v0.") == true)
        #expect(try await client.request(["get_property", "input-ipc-server"], id: 4)["data"] as? String == socketPath)
        #expect(try await client.request(["get_property", "vf"], id: 5)["data"] is [Any])
        let params = try await client.request(["get_property", "video-params"], id: 6)["data"] as? [String: Any]
        #expect(params?["pixelformat"] as? String == "yuv420p")
        let fps = try await client.request(["get_property", "container-fps"], id: 7)["data"] as? Double
        #expect(abs((fps ?? 0) - 23.976) < 0.001)
        #expect(try await client.request(["get_property", "estimated-vf-fps"], id: 8)["data"] as? Double == fps)
        #expect(try await client.request(["get_property", "video-codec"], id: 9)["data"] as? String == MPVFormat.codecName(.h264))
        #expect(try await client.request(["get_property", "duration"], id: 10)["data"] as? Double == 60)
        #expect(try await client.request(["get_property", "pause"], id: 11)["data"] as? Bool == false)
        #expect(try await client.request(["get_property", "nonexistent"], id: 12)["error"] as? String == "property unavailable")
        #expect(try await client.request(["frobnicate"], id: 13)["error"] as? String == "invalid parameter")
        #expect(try await client.request(["set_property", "pause", true], id: 14)["error"] as? String == "success")
        #expect(player.value(of: .playbackPaused))
    }

    @Test func reportsObservedProperties() async throws {
        let client = try await connected()
        defer { ipc.stop() }
        #expect(try await client.request(["get_property", "path"], id: 1)["error"] as? String == "property unavailable")
        #expect(try await client.request(["observe_property", 2, "path"], id: 2)["error"] as? String == "success")
        let initial = try await client.next()
        #expect(initial["event"] as? String == "property-change")
        #expect(initial["data"] == nil, "Unavailable without media")

        player.set(.playbackPath, to: "/movies/b.mkv")
        let change = try await client.next()
        #expect(change["id"] as? Int == 2)
        #expect(change["data"] as? String == "/movies/b.mkv")
        player.send(.playbackRestart)
        #expect(try await client.next()["event"] as? String == "playback-restart")
    }

    @Test func addsAndRemovesTheFilterAsAnEntry() async throws {
        player.set(.renderFrameNodes, to: [["type": .string("vapoursynth.script"), "bypass": .bool(false), "script": .string("a.vpy")]])
        let client = try await connected()
        defer { ipc.stop() }
        let file = directory.appending(path: "1a2b.py").path(percentEncoded: false)

        let added = try await client.request(["vf", "add", "@svp:vapoursynth=\(file):4:25"], id: 1)
        #expect(added["error"] as? String == "success")
        var nodes = player.value(of: .renderFrameNodes)
        #expect(nodes.count == 2)
        #expect(nodes.last?["type"] == .string("vapoursynth.svp"))
        #expect(nodes.last?["script"] == .string("1a2b.py"))
        let listed = try await client.request(["get_property", "vf"], id: 2)["data"] as? [[String: Any]]
        #expect(listed?.first?["label"] as? String == "svp")

        // settings.json replacing the list keeps the filter.
        player.set(.renderFrameNodes, to: [])
        #expect(player.value(of: .renderFrameNodes).map { $0["type"] } == [.string("vapoursynth.svp")])

        let removed = try await client.request(["vf", "remove", "vapoursynth=\(file):4:25,@svp"], id: 3)
        #expect(removed["error"] as? String == "success")
        nodes = player.value(of: .renderFrameNodes)
        #expect(nodes.isEmpty)
        #expect(try await (client.request(["get_property", "vf"], id: 4)["data"] as? [Any])?.isEmpty == true)
    }

    /// SVP reconnects after each file; once it quits, its filter goes.
    @Test func removesTheFilterAfterTheLastClientLeaves() async throws {
        // A grace no test outlasts: the reconnect reaches the main actor through the socket's queue, which a loaded
        // machine can delay past a short one.
        ipc = MPVIPC(player: player, scripts: scripts, filterGrace: .seconds(60))
        var client: MPVTestClient? = try await connected()
        defer { ipc.stop() }
        let file = directory.appending(path: "1a2b.py").path(percentEncoded: false)
        _ = try await client?.request(["vf", "add", "@svp:vapoursynth=\(file):4:25"], id: 1)
        #expect(player.value(of: .renderFrameNodes).count == 1)

        client = nil
        try await waitUntil { self.ipc.filterRemoval != nil }
        let again = try MPVTestClient(path: socketPath)
        #expect(try await again.request(["get_property", "vf"], id: 1)["error"] as? String == "success")
        let removal = try #require(ipc.filterRemoval)
        try #require(removal.isCancelled, "A client within the grace cancels the removal")
        await removal.value
        #expect(player.value(of: .renderFrameNodes).count == 1, "A client within the grace keeps it")
        withExtendedLifetime(again) {}
    }

    @Test func removesTheFilterOnceNoClientReturns() async throws {
        var client: MPVTestClient? = try await connected()
        defer { ipc.stop() }
        let file = directory.appending(path: "1a2b.py").path(percentEncoded: false)
        _ = try await client?.request(["vf", "add", "@svp:vapoursynth=\(file):4:25"], id: 1)
        client = nil
        try await waitUntil { self.player.value(of: .renderFrameNodes).isEmpty }
    }

    @Test func refusesScriptsOutsideSVPsFolder() async throws {
        let client = try await connected()
        defer { ipc.stop() }
        let reply = try await client.request(["vf", "add", "@svp:vapoursynth=/tmp/evil.py:4:25"], id: 1)
        #expect(reply["error"] as? String == "error running command")
        #expect(try await client.request(["vf", "add", "@x:lavfi=[yadif]"], id: 2)["error"] as? String != "success")
        #expect(player.value(of: .renderFrameNodes).isEmpty)
    }

    @Test func leavesALiveSocketAlone() async throws {
        let other = MPVSocketServer(onLine: { _, _ in }, onClose: { _ in })
        #expect(other.queue.sync { other.start(paths: [socketPath]) } == socketPath)
        defer { other.queue.sync { other.stop() } }
        let second = directory.appending(path: "second.sock").path(percentEncoded: false)
        // A stale file: nothing listens on it.
        FileManager.default.createFile(atPath: second, contents: nil)
        defer { ipc.stop() }
        #expect(try await started([socketPath, second]) == second)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            try #require(ContinuousClock.now < deadline, "timed out")
            try await Task.sleep(for: .milliseconds(2))
        }
    }
}

/// SVP Manager's end: one request at a time, reading lines off the main thread so the server can answer.
final class MPVTestClient: Sendable {
    private let fd: Int32

    init(path: String) throws {
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        let address = try #require(MPVSocketServer.address(path))
        try #require(MPVSocketServer.withAddress(address) { connect(fd, $0, $1) } == 0)
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    deinit {
        close(fd)
    }

    /// The reply to `command`, skipping events.
    func request(_ command: [Any], id: Int) async throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: ["command": command, "request_id": id])
        let line = String(decoding: data, as: UTF8.self) + "\n"
        _ = line.withCString { write(fd, $0, strlen($0)) }
        while true {
            let message = try await next()
            if message["request_id"] as? Int == id { return message }
        }
    }

    func next() async throws -> [String: Any] {
        let line = try #require(await Task.detached { self.readLine() }.value, "no line")
        return try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
    }

    private func readLine() -> String? {
        var bytes: [UInt8] = []
        var byte: UInt8 = 0
        while read(fd, &byte, 1) == 1 {
            if byte == UInt8(ascii: "\n") { return String(decoding: bytes, as: UTF8.self) }
            bytes.append(byte)
        }
        return nil
    }
}
