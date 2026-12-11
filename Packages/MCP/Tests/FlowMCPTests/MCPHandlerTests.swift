@testable import FlowMCP
import FlowController
import FlowDiagnostics
import FlowMedia
import FlowPlayerAPI
import Foundation
import Testing

@MainActor
struct MCPHandlerTests {
    let stub = StubPlayer()
    let handler: MCPHandler
    let clip = URL(filePath: "/tmp/flow-mcp/clip.mp4")

    init() {
        handler = MCPHandler(player: stub.controller)
    }

    // MARK: Protocol

    @Test(arguments: [("2025-06-18", "2025-06-18"), ("2025-03-26", "2025-03-26"), ("1999-01-01", "2025-11-25")])
    func initializeNegotiatesVersion(requested: String, expected: String) async throws {
        let response = try await rpc(handler, "initialize", ["protocolVersion": .string(requested), "capabilities": [:]])
        #expect(response["result"]?["protocolVersion"]?.string == expected)
        #expect(response["result"]?["capabilities"]?["tools"] != nil)
        #expect(response["result"]?["serverInfo"]?["name"] == "flow")
    }

    @Test func idsEchoUnchanged() async throws {
        #expect(try await rpc(handler, "ping", id: 7)["id"] == 7)
        #expect(try await rpc(handler, "ping", id: "a")["id"] == "a")
        let data = try #require(await handler.respond(to: Data(#"{"jsonrpc":"2.0","id":42,"method":"ping"}"#.utf8)))
        #expect(String(decoding: data, as: UTF8.self) == #"{"id":42,"jsonrpc":"2.0","result":{}}"#)
    }

    @Test func notificationsAndResponsesGetNoReply() async {
        let notification: JSONValue = ["jsonrpc": "2.0", "method": "notifications/initialized"]
        #expect(await handler.respond(to: notification.encoded()) == nil)
        let response: JSONValue = ["jsonrpc": "2.0", "id": 1, "result": [:]]
        #expect(await handler.respond(to: response.encoded()) == nil)
    }

    @Test(arguments: [
        ("{", -32_700),
        (#"[{"jsonrpc":"2.0","id":1,"method":"ping"}]"#, -32_600),
        (#"{"id":1,"method":"ping"}"#, -32_600),
        (#"{"jsonrpc":"2.0","id":1,"method":"resources/list"}"#, -32_601),
        (#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"eject"}}"#, -32_602),
    ])
    func protocolErrors(body: String, code: Double) async throws {
        let data = try #require(await handler.respond(to: Data(body.utf8)))
        #expect(try JSONValue(decoding: data)["error"]?["code"]?.number == code)
    }

    @Test func listsTools() async throws {
        let tools = try #require(await rpc(handler, "tools/list")["result"]?["tools"]?.array)
        #expect(tools.compactMap { $0["name"]?.string } == ["load", "play", "pause", "stop", "seek", "command", "set", "status", "statistics"])
        #expect(tools.allSatisfy { $0["inputSchema"]?["type"] == "object" && $0["description"]?.string != nil })
        #expect(tools[4]["inputSchema"]?["required"] == ["seconds"])
        #expect(tools[6]["inputSchema"]?["properties"]?["property"]?["enum"] == [
            "playback.paused", "playback.rate", "audio.volume", "audio.mute", "audio.normalize", "audio.passthrough", "video.rotate",
            "video.brightness", "video.contrast", "video.saturation", "video.gamma", "video.sync", "render.scale", "render.scale-light", "render.tonemap",
            "render.dither", "render.frame-nodes", "sub.track", "sub.delay", "sub.scale", "sub.pos", "window.thumbnails", "window.fullscreen",
        ])
        #expect(tools[6]["inputSchema"]?["properties"]?["value"]?["type"] == ["boolean", "number", "integer", "string", "array", "null"])
        #expect(tools[6]["inputSchema"]?["properties"]?["value"]?["items"] == ["type": "object"])
        #expect(tools[6]["description"]?.string?.contains("audio.volume (number): Volume in percent") == true)
        #expect(tools[7...].allSatisfy { $0["annotations"]?["readOnlyHint"] == true })
        #expect(tools[..<7].allSatisfy { $0["annotations"]?["destructiveHint"] == false })
    }

    // MARK: Tools

    @Test func statusReportsEveryProperty() async throws {
        stub.controller.publish(.playbackPosition, MediaTime(seconds: 12.345_678))
        let (text, isError) = try await callTool(handler, "status")
        #expect(!isError)
        #expect(try JSONValue(decoding: Data(text.utf8)) == [
            "playback.state": "idle",
            "playback.path": nil,
            "playback.error": nil,
            "playback.position": 12.346,
            "playback.duration": nil,
            "playback.seekable": false,
            "playback.tracks": [],
            "playback.schemes": ["file"],
            "playback.paused": false,
            "playback.rate": 1,
            "audio.volume": 100,
            "audio.mute": false,
            "audio.normalize": false,
            "audio.passthrough": false,
            "video.rotate": 0,
            "video.brightness": 0, "video.contrast": 0, "video.saturation": 0, "video.gamma": 0,
            "video.sync": "display-resample",
            "video.display-size": nil,
            "render.scale": "bilinear",
            "render.scale-light": "auto",
            "render.scalers": [],
            "render.tonemap": "auto",
            "render.tonemappers": [],
            "render.dither": "auto",
            "render.ditherers": [],
            "render.frame-nodes": [],
            "render.node-types": [],
            "sub.track": nil, "sub.delay": 0, "sub.scale": 1, "sub.pos": 100,
            "window.thumbnails": true,
            "window.fullscreen": false,
            "mcp.enabled": false,
        ])
    }

    /// Tracks by their Swift field names; a missing language or title is left out.
    @Test func statusListsTracks() async throws {
        stub.controller.publish(.playbackTracks, [
            PlayerTrack(kind: .video, number: 1, codec: .h264, isDefault: true, isSelected: true),
            PlayerTrack(kind: .subtitle, number: 1, codec: .movText, language: "eng", title: "SDH"),
        ])
        #expect(try await status()["playback.tracks"] == [
            ["kind": "video", "number": 1, "codec": "h264", "isDefault": true, "isSelected": true],
            ["kind": "subtitle", "number": 1, "codec": "mov_text", "language": "eng", "title": "SDH", "isDefault": false, "isSelected": false],
        ])
    }

    @Test func statisticsReportEveryField() async throws {
        let display = DisplayCounters(framesSubmitted: 9, lastPassCount: 1, totalGPUTime: 1_500_000)
        stub.controller.provideStatistics {
            PlayerStatistics(
                playback: PlayerStatistics.Playback(framesDropped: 2, framesHidden: 3, presentationLatency: 8_000_000),
                display: display,
                planPassCount: 1,
                planRedrawPassCount: 1
            )
        }
        let (text, isError) = try await callTool(handler, "statistics")
        #expect(!isError)
        let statistics = try JSONValue(decoding: Data(text.utf8))
        #expect(statistics["planPassCount"] == 1)
        #expect(statistics["planRedrawPassCount"] == 1)
        #expect(statistics["playback"]?["framesDropped"] == 2 && statistics["playback"]?["framesHidden"] == 3)
        #expect(statistics["playback"]?["presentationLatency"] == 8_000_000)
        #expect(statistics["display"]?["framesSubmitted"] == 9)
        #expect(statistics["display"]?["totalGPUTime"] == 1_500_000)
        // Field names come from the Swift structs, so a new field must reach the JSON too.
        for (group, value) in [("playback", PlayerStatistics.Playback() as Any), ("display", display)] {
            for case let label? in Mirror(reflecting: value).children.map(\.label) {
                #expect(statistics[group]?[label]?.number != nil, "\(group).\(label)")
            }
        }
    }

    @Test func statisticsHaveNoDisplayBeforeAttach() async throws {
        let statistics = try await JSONValue(decoding: Data(callTool(handler, "statistics").text.utf8))
        #expect(statistics["display"] == .null)
        #expect(statistics["video"] == .null)
        #expect(statistics["components"]?["videoDecoder"] == .null)
        #expect(statistics["playback"]?["framesRendered"] == 0)
    }

    @Test func statisticsReportTheVideoFormats() async throws {
        let source = VideoFormat(
            codec: .hevc, profile: 2, bitDepth: 10, chromaFormat: .yuv420, chromaBitDepth: 10,
            size: PixelSize(width: 3840, height: 2160),
            color: ColorInfo(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL),
            hdr: HDRMetadata(displayLuminance: 0.005...1000, maxCLL: 1000, maxFALL: 400),
            frameRate: FrameRate(60)
        )
        let output = PlayerStatistics.Output(
            size: PixelSize(width: 1920, height: 1080),
            pixelFormat: "rgb10a2Unorm",
            color: OutputColor(primaries: .bt2020, transfer: .smpte2084, dynamicRange: .extended, toneMapping: .compositor(HDRMetadata())),
            sourceColor: source.color,
            toneMapper: "system"
        )
        let video = PlayerStatistics.Video(source: source, pixelFormat: "p010", isNativeLayout: false, output: output)
        var components = ActiveComponents()
        components.videoDecoder = "videotoolbox"
        stub.controller.provideStatistics { PlayerStatistics(components: components, video: video) }
        let statistics = try await JSONValue(decoding: Data(callTool(handler, "statistics").text.utf8))
        #expect(statistics["components"]?["videoDecoder"] == "videotoolbox")
        #expect(statistics["components"]?["presenter"] == .null)
        #expect(statistics["video"]?["pixelFormat"] == "p010")
        #expect(statistics["video"]?["isNativeLayout"] == false)
        #expect(statistics["video"]?["source"]?["chromaFormat"] == "4:2:0")
        #expect(statistics["video"]?["source"]?["color"]?["transfer"] == "smpte2084")
        #expect(statistics["video"]?["source"]?["hdr"]?["displayLuminance"] == [0.005, 1000])
        #expect(statistics["video"]?["output"]?["color"]?["dynamicRange"] == "extended")
        #expect(statistics["video"]?["output"]?["color"]?["toneMapping"] == "compositor")
        #expect(statistics["video"]?["output"]?["sourceColor"]?["matrix"] == "bt2020NCL")
        #expect(statistics["video"]?["output"]?["toneMapper"] == "system")
        #expect(statistics["video"]?["output"]?["size"]?["width"] == 1920)
        for label in Mirror(reflecting: ActiveComponents()).children.compactMap(\.label) {
            #expect(statistics["components"]?[label] != nil, "components.\(label)")
        }
    }

    @Test func loadOpensAndPlays() async throws {
        try stub.controller.set(.playbackPaused, to: true)
        let (text, isError) = try await callTool(handler, "load", ["url": .string(clip.path)])
        #expect(!isError)
        #expect(stub.loads == [LoadRequest(clip)], "The engine's load plays a new file")
        #expect(!stub.controller.value(of: .playbackPaused))
        let status = try JSONValue(decoding: Data(text.utf8))
        #expect(status["playback.duration"] == 90)
        #expect(status["playback.state"] == "playing")
        #expect(status["playback.path"] == .string(clip.path))
    }

    private func status() async throws -> JSONValue {
        try await JSONValue(decoding: Data(callTool(handler, "status").text.utf8))
    }

    @Test func statusReadsThePlayerState() async throws {
        func state() async throws -> JSONValue? { try await status()["playback.state"] }
        _ = try await callTool(handler, "load", ["url": .string(clip.path)])
        _ = try await callTool(handler, "pause")
        #expect(try await state() == "paused")
        stub.controller.publish(.playbackState, .ended)
        #expect(try await state() == "ended")
        _ = try await callTool(handler, "stop")
        #expect(try await state() == "idle")
    }

    @Test func failedLoadReportsTheError() async throws {
        stub.loadError = PlayerError(.unsupportedFormat, detail: "demuxer: ffmpeg: invalid data")
        let message = "unsupportedFormat: The file format isn’t supported. (demuxer: ffmpeg: invalid data)"
        #expect(try await callTool(handler, "load", ["url": .string(clip.path)]) == (message, true))
        let failed = try await status()
        #expect(failed["playback.state"] == "error")
        #expect(failed["playback.error"] == [
            "code": "unsupportedFormat",
            "message": "The file format isn’t supported.",
            "detail": "demuxer: ffmpeg: invalid data",
        ])
        _ = try await callTool(handler, "stop")
        #expect(try await status()["playback.state"] == "idle")
        #expect(try await status()["playback.error"] == .null)
    }

    @Test func cancelledLoadIsToolError() async throws {
        stub.loadError = CancellationError()
        #expect(try await callTool(handler, "load", ["url": .string(clip.path)]) == ("cancelled", true))
    }

    @Test(arguments: [("play", JSONValue.object([:])), ("pause", JSONValue.object([:])), ("seek", JSONValue.object(["seconds": 1]))])
    func transportNeedsMedia(name: String, arguments: JSONValue) async throws {
        #expect(try await callTool(handler, name, arguments) == ("notLoaded: No file is open.", true))
        #expect(stub.commands.isEmpty && stub.seeks.isEmpty)
    }

    @Test func mediaURLAcceptsPathsAndRegisteredSchemes() throws {
        let file = ["file"]
        #expect(try PlayerTools.mediaURL("~/a.mkv", schemes: file) == URL(filePath: NSString(string: "~/a.mkv").expandingTildeInPath))
        #expect(try PlayerTools.mediaURL("file:///tmp/a.mkv", schemes: file) == URL(filePath: "/tmp/a.mkv"))
        #expect(throws: PlayerTools.Failure.invalidArguments("url must be an absolute path or a URL with one of these schemes: file")) {
            try PlayerTools.mediaURL("a.mkv", schemes: file)
        }
        #expect(try PlayerTools.mediaURL("smb://host/a.mkv", schemes: ["file", "smb"]).scheme == "smb")
        #expect(throws: PlayerTools.Failure.invalidArguments("url must be an absolute path")) { try PlayerTools.mediaURL("a.mkv", schemes: []) }
    }

    /// Schemes come from `playback.schemes`, not a list in MCP.
    @Test func loadRejectsUnregisteredSchemes() async throws {
        let (text, isError) = try await callTool(handler, "load", ["url": "https://example.com/a.m3u8"])
        #expect(isError)
        #expect(text == "https URLs are not supported; url must be an absolute path or a URL with one of these schemes: file")
        #expect(stub.loads.isEmpty)
    }

    @Test func loadFailureIsToolError() async throws {
        let (text, isError) = try await callTool(handler, "load", ["url": "clip.mp4"])
        #expect(isError)
        #expect(text.contains("absolute path"))
        stub.loadError = CommandError.unknownCommand("load")
        #expect(try await callTool(handler, "load", ["url": .string(clip.path)]) == ("unknown command: load", true))
        #expect(stub.loads.isEmpty)
    }

    @Test func transportCommands() async throws {
        _ = try await callTool(handler, "load", ["url": .string(clip.path)])
        for name in ["pause", "play", "stop"] {
            #expect(try await !callTool(handler, name).isError)
        }
        #expect(stub.commands == ["pause", "play", "stop"])
    }

    @Test func seekDefaultsToExact() async throws {
        _ = try await callTool(handler, "load", ["url": .string(clip.path)])
        _ = try await callTool(handler, "seek", ["seconds": 30])
        _ = try await callTool(handler, "seek", ["seconds": 5.5, "mode": "keyframe"])
        #expect(stub.seeks == [SeekRequest(to: MediaTime(seconds: 30)), SeekRequest(to: MediaTime(seconds: 5.5), mode: .keyframe)])
        #expect(try await callTool(handler, "seek", ["seconds": -1]).isError)
        #expect(try await callTool(handler, "seek", ["seconds": 1, "mode": "fast"]).isError)
        #expect(stub.seeks.count == 2)
    }

    @Test func relativeSeekTakesNegativeOffsets() async throws {
        _ = try await callTool(handler, "load", ["url": .string(clip.path)])
        _ = try await callTool(handler, "seek", ["seconds": 30])
        let (text, isError) = try await callTool(handler, "seek", ["seconds": -10, "relative": true])
        #expect(!isError)
        #expect(stub.seeks.last == SeekRequest(by: MediaTime(seconds: -10)))
        #expect(text.contains(#""playback.position":20"#))
        #expect(try await callTool(handler, "seek", ["seconds": 1, "relative": "yes"]).isError)
        #expect(stub.seeks.count == 2)
    }

    @Test func setNormalizesValues() async throws {
        let (text, isError) = try await callTool(handler, "set", ["property": "audio.volume", "value": 150])
        #expect(!isError)
        #expect(text.contains(#""audio.volume":100"#))
        _ = try await callTool(handler, "set", ["property": "audio.mute", "value": true])
        _ = try await callTool(handler, "set", ["property": "playback.rate", "value": 2])
        _ = try await callTool(handler, "set", ["property": "video.rotate", "value": -90])
        _ = try await callTool(handler, "set", ["property": "window.fullscreen", "value": true])
        #expect(stub.controller.value(of: .audioMute))
        #expect(stub.controller.value(of: StubPlayer.fullScreen))
        #expect(stub.controller.value(of: .playbackRate) == 2)
        #expect(stub.controller.value(of: .videoRotate) == 270)
    }

    @Test(arguments: [
        (JSONValue.string("video.rotate"), JSONValue.number(45), "invalid value for video.rotate"),
        ("video.rotate", 90.5, "invalid value for video.rotate"),
        ("audio.mute", 1, "invalid value for audio.mute"),
        ("audio.volume", "loud", "invalid value for audio.volume"),
        (
            "playback.position",
            3,
            "property must be one of playback.paused, playback.rate, audio.volume, audio.mute, audio.normalize, audio.passthrough, video.rotate, "
                + "video.brightness, video.contrast, video.saturation, video.gamma, video.sync, render.scale, render.scale-light, render.tonemap, "
                + "render.dither, render.frame-nodes, sub.track, sub.delay, sub.scale, sub.pos, window.thumbnails, window.fullscreen"
        ),
        ("audio.mute", nil, "invalid value for audio.mute"),
    ])
    func setRejectsInvalidValues(property: JSONValue, value: JSONValue, message: String) async throws {
        #expect(try await callTool(handler, "set", ["property": property, "value": value]) == (message, true))
    }
}

// MARK: Sync

extension MCPHandlerTests {
    /// `sync` by `PlayerStatistics.Sync`'s field names, the mode by its `video.sync` value; `audio` with nothing loaded.
    @Test func statisticsReportTheVideoSync() async throws {
        let idle = try await JSONValue(decoding: Data(callTool(handler, "statistics").text.utf8))
        #expect(idle["sync"] == ["mode": "audio", "videoSpeed": 1, "audioSpeed": 1, "vsyncsPerFrame": nil, "slips": 0])

        let sync = PlayerStatistics.Sync(mode: .displayResample, videoSpeed: 1.001, audioSpeed: 1.000_98, vsyncsPerFrame: 2.5, slips: 1)
        stub.controller.provideStatistics { PlayerStatistics(sync: sync) }
        let statistics = try await JSONValue(decoding: Data(callTool(handler, "statistics").text.utf8))
        #expect(statistics["sync"] == ["mode": "display-resample", "videoSpeed": 1.001, "audioSpeed": 1.000_98, "vsyncsPerFrame": 2.5, "slips": 1])
        for case let label? in Mirror(reflecting: sync).children.map(\.label) {
            #expect(statistics["sync"]?[label] != nil, "sync.\(label)")
        }
    }
}

// MARK: Modules

extension MCPHandlerTests {
    /// `modules.list` and `modules.disabled` as the composition root registers them.
    func registerModuleProperties() throws -> VocabularyRegistrar {
        let registrar = stub.controller.makeRegistrar(owner: "modules")
        try registrar.register(PropertyDescriptor(.modulesList, default: [], readOnly: true, summary: "Modules."))
        try registrar.register(PropertyDescriptor(.modulesDisabled, default: [], savable: true, summary: "Disabled modules."))
        return registrar
    }

    /// Listed by `status`, and the list of ids writable with `set`.
    @Test func statusListsModulesAndSetDisablesThem() async throws {
        let registrar = try registerModuleProperties()
        registrar.publish(.modulesList, [
            PlayerModule(id: "dev.lanstar.flow.metal", name: "Metal", isDisabled: true, isActive: true, onlyProviderOf: ["presenter"]),
            PlayerModule(
                id: "com.example.av1",
                name: "AV1",
                version: "1.0.0",
                source: "file",
                placement: .first,
                isDisabled: false,
                isActive: false,
                failure: "no fonts"
            ),
        ])
        #expect(try await status()["modules.list"] == [
            ["id": "dev.lanstar.flow.metal", "name": "Metal", "isDisabled": true, "isActive": true, "needsRestart": false, "onlyProviderOf": ["presenter"]],
            [
                "id": "com.example.av1", "name": "AV1", "version": "1.0.0", "source": "file", "placement": "first", "isDisabled": false, "isActive": false,
                "needsRestart": false, "failure": "no fonts", "onlyProviderOf": [],
            ],
        ])
        let (_, isError) = try await callTool(handler, "set", ["property": "modules.disabled", "value": ["com.example.av1"]])
        #expect(!isError)
        #expect(stub.controller.value(of: .modulesDisabled) == ["com.example.av1"])
    }

    /// Strict clients reject an array type without `items`.
    @Test func setSchemaGivesArrayElements() async throws {
        _ = try registerModuleProperties()
        let tools = try #require(await rpc(handler, "tools/list")["result"]?["tools"]?.array)
        let set = try #require(tools.first { $0["name"] == "set" })
        #expect(set["inputSchema"]?["properties"]?["value"] == [
            "type": ["boolean", "number", "integer", "string", "array", "null"],
            "items": ["type": ["object", "string"]],
        ])
        #expect(set["description"]?.string?.contains("modules.disabled (array of string): Disabled modules.") == true)
    }

    @Test(arguments: [[1], [["a"]], [["id": "a"]]] as [JSONValue])
    func setRejectsArraysOfOtherThanStrings(value: JSONValue) async throws {
        _ = try registerModuleProperties()
        let result = try await callTool(handler, "set", ["property": "modules.disabled", "value": value])
        #expect(result == ("invalid value for modules.disabled", true))
        #expect(stub.controller.value(of: .modulesDisabled).isEmpty)
    }
}

// MARK: Frame nodes

extension MCPHandlerTests {
    /// `render.node-types` describes each parameter; `render.frame-nodes` takes JSON objects, normalized by them.
    @Test func frameNodesAreObjectsDescribedByNodeTypes() async throws {
        stub.controller.publish(.renderNodeTypes, [
            PlayerNodeType(id: "blur", title: "Blur", runtime: "mock-frame", parameters: [
                NodeParameter(name: "radius", title: "Radius", kind: .number(1...8, isInteger: true), defaultValue: .int(2)),
                NodeParameter(name: "script", title: "Script", kind: .file(extensions: ["vpy"]), defaultValue: .string("")),
            ], files: ["script": ["a.vpy"]]),
        ])
        let parameters: JSONValue = [
            ["name": "radius", "title": "Radius", "kind": "integer", "minimum": 1, "maximum": 8, "default": 2],
            ["name": "script", "title": "Script", "kind": "file", "extensions": ["vpy"], "files": ["a.vpy"], "default": ""],
        ]
        let blur: JSONValue = [
            "id": "blur", "title": "Blur", "runtime": "mock-frame", "graph": "frame", "addable": true, "parameters": parameters,
        ]
        #expect(try await status()["render.node-types"] == [blur])
        let (_, isError) = try await callTool(handler, "set", ["property": "render.frame-nodes", "value": [["type": "blur", "radius": 20]]])
        #expect(!isError)
        #expect(stub.controller.value(of: .renderFrameNodes) == [
            ["radius": .int(8), "type": .string("blur"), "bypass": .bool(false), "script": .string("")],
        ])
        #expect(try await status()["render.frame-nodes"] == [["type": "blur", "bypass": false, "radius": 8, "script": ""]])
        let rejected = try await callTool(handler, "set", ["property": "render.frame-nodes", "value": [["radius": 1]]])
        #expect(rejected == ("invalid value for render.frame-nodes", true))
    }
}

// MARK: Command lines

extension MCPHandlerTests {
    /// The line runs as flow -c and key bindings run it, with the same messages.
    @Test func commandRunsLinesAsKeyBindings() async throws {
        #expect(try await !callTool(handler, "command", ["command": "cycle video.rotate"]).isError)
        #expect(stub.controller.value(of: .videoRotate) == 90)
        #expect(try await !callTool(handler, "command", ["command": "add audio.volume -5"]).isError)
        #expect(stub.controller.value(of: .audioVolume) == 95)
        #expect(try await !callTool(handler, "command", ["command": "set audio.volume 40"]).isError)
        #expect(stub.controller.value(of: .audioVolume) == 40)
        #expect(try await callTool(handler, "command", ["command": "set render.frame-nodes []"]) == ("not settable as text: render.frame-nodes", true))
        #expect(try await callTool(handler, "command", ["command": #"set sub.track "1"#]) == (#"invalid arguments: set sub.track "1"#, true))
        #expect(try await callTool(handler, "command", ["command": ""]) == ("empty command", true))
        #expect(try await callTool(handler, "command", ["command": "eject"]) == ("unknown command: eject", true))
        #expect(try await callTool(handler, "command", ["command": "seek x"]) == ("invalid arguments: seek x", true))
        #expect(try await callTool(handler, "command", ["command": "cycle audio.volume"]) == ("invalid value for audio.volume", true))
        #expect(try await callTool(handler, "command", ["command": "seek 5"]) == ("notLoaded: No file is open.", true))
        _ = try await callTool(handler, "load", ["url": .string(clip.path)])
        _ = try await callTool(handler, "command", ["command": "seek 5"])
        #expect(stub.seeks == [SeekRequest(by: MediaTime(seconds: 5))])
    }

    /// As with `set`: an agent must not stop or move the server it talks through.
    @Test(arguments: [
        ("cycle mcp.enabled", "mcp.enabled"), ("cycle  mcp.enabled down", "mcp.enabled"), ("add mcp.port 1", "mcp.port"), ("add mcp.enabled", "mcp.enabled"),
        ("set mcp.enabled yes", "mcp.enabled"), (#"set "mcp.enabled" 'yes' # quoted"#, "mcp.enabled"), ("set mcp.port 1", "mcp.port"),
    ])
    func commandCannotChangeMCPProperties(line: String, property: String) async throws {
        #expect(try await callTool(handler, "command", ["command": .string(line)]) == ("\(property) cannot be changed through MCP", true))
        #expect(stub.controller.value(of: PropertyKey<Bool>("mcp.enabled")) == false)
    }

    /// Built-in commands, then the frontend's and modules'.
    @Test func commandDescriptionListsRegisteredCommands() async throws {
        try stub.controller.makeRegistrar(owner: "app").register(CommandKey<Void>("playlist-next"), summary: "Opens the next file.") {}
        let tools = try #require(await rpc(handler, "tools/list")["result"]?["tools"]?.array)
        let command = try #require(tools.first { $0["name"] == "command" })
        let description = try #require(command["description"]?.string)
        let lines = description.split(separator: "\n").dropFirst()
        #expect(lines.map { String($0.dropFirst(2).prefix { $0 != " " && $0 != ":" }) }
            == ["seek", "set", "add", "cycle", "play", "pause", "stop", "frame-step", "playlist-next"])
        #expect(lines.first == "- seek <seconds> [relative|absolute] [exact|keyframe]: \(CommandDescriptor.builtins[0].summary)")
        #expect(lines.last == "- playlist-next: Opens the next file.")
        #expect(command["inputSchema"]?["required"] == ["command"])
    }
}

extension MCPHandlerTests {
    @Test func statisticsReportTheFrameGraphAndDisplayNodes() async throws {
        let segment = PlayerStatistics.FrameSegment(
            runtime: "vapoursynth", nodes: ["vapoursynth.script"], outputFrames: 48, time: 96_000_000, frameRate: FrameRate(48)
        )
        let node = PlayerStatistics.NodeStatus(id: "vapoursynth.script", position: .frame(entry: 0), segment: 0)
        stub.controller.provideStatistics {
            PlayerStatistics(
                frameSegments: [segment],
                prereadFrames: 5,
                nodes: [
                    node,
                    PlayerStatistics.NodeStatus(id: "missing", position: .frame(entry: 1), skippedReason: "no node type missing"),
                    PlayerStatistics.NodeStatus(
                        id: "sharpen", position: .display(hook: "scaled", entry: nil), pass: 1, gpuFrames: 4, gpuTime: 2_000_000, sharesPass: true
                    ),
                    PlayerStatistics.NodeStatus(
                        id: "luma.glsl#0@luma",
                        position: .display(hook: "plane(luma)", entry: 0),
                        skippedReason: "plane(luma) is not available",
                        userShader: "luma.glsl"
                    ),
                    PlayerStatistics.NodeStatus(
                        id: "slow.glsl#0@main", position: .display(hook: "main", entry: 1), bypassReason: "took 50.0 ms", userShader: "slow.glsl"
                    ),
                ]
            )
        }
        let statistics = try await JSONValue(decoding: Data(callTool(handler, "statistics").text.utf8))
        #expect(statistics["frameSegments"] == [
            ["runtime": "vapoursynth", "nodes": ["vapoursynth.script"], "bypassReason": .null, "outputFrames": 48, "time": 96_000_000, "frameRate": 48],
        ])
        #expect(statistics["prereadFrames"] == 5)
        let unmeasured: [String: JSONValue] = ["bypassReason": .null, "userShader": .null, "gpuFrames": 0, "gpuTime": 0, "sharesPass": false]
        func row(_ fields: [String: JSONValue]) -> JSONValue {
            .object(unmeasured.merging(fields) { _, new in new })
        }
        #expect(statistics["nodes"] == [
            row(["id": "vapoursynth.script", "position": "frame", "entry": 0, "hook": .null, "segment": 0, "pass": .null, "skippedReason": .null]),
            row(["id": "missing", "position": "frame", "entry": 1, "hook": .null, "segment": .null, "pass": .null, "skippedReason": "no node type missing"]),
            row([
                "id": "sharpen", "position": "display", "entry": .null, "hook": "scaled", "segment": .null, "pass": 1, "skippedReason": .null,
                "gpuFrames": 4, "gpuTime": 2_000_000, "sharesPass": true,
            ]),
            row([
                "id": "luma.glsl#0@luma", "position": "display", "entry": 0, "hook": "plane(luma)", "segment": .null, "pass": .null,
                "skippedReason": "plane(luma) is not available", "userShader": "luma.glsl",
            ]),
            row([
                "id": "slow.glsl#0@main", "position": "display", "entry": 1, "hook": "main", "segment": .null, "pass": .null,
                "skippedReason": .null, "bypassReason": "took 50.0 ms", "userShader": "slow.glsl",
            ]),
        ])
        guard case .array(let segments) = statistics["frameSegments"], case .array(let nodes) = statistics["nodes"] else { return }
        for label in Mirror(reflecting: segment).children.compactMap(\.label) {
            #expect(segments.first?[label] != nil, "frameSegments.\(label)")
        }
        for label in Mirror(reflecting: node).children.compactMap(\.label) where label != "position" {
            #expect(nodes.first?[label] != nil, "nodes.\(label)")
        }
    }
}
