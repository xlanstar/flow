import FlowDiagnostics
import FlowMedia
import FlowPlayerAPI
import Foundation

/// MCP tools over `PlayerAPI`. Each but `statistics` returns the player status so the agent sees the effect.
@MainActor
final class PlayerTools {
    let player: any PlayerAPI

    init(player: any PlayerAPI) {
        self.player = player
    }

    enum Failure: Error, Equatable {
        case unknownTool(String)
        /// Reported as a tool error so the agent can correct the call.
        case invalidArguments(String)
    }

    /// `tools/list` result: the fixed tools plus `command` and `set`, generated from the command and property catalogs.
    var definitions: JSONValue {
        guard case .array(var tools) = Self.fixedDefinitions else { return .null }
        tools.insert(contentsOf: [commandDefinition, setDefinition], at: tools.count - 2)
        return .array(tools)
    }

    /// `mcp.*`: an agent must not stop or move the server it talks through, neither with `set` nor with `command`.
    private static func isProtected(_ property: String) -> Bool {
        property.hasPrefix("mcp.")
    }

    private var writableProperties: [PropertyDescriptor] {
        player.properties.filter { !$0.isReadOnly && !Self.isProtected($0.name) }
    }

    private var setDefinition: JSONValue {
        let writable = writableProperties
        var value: [String: JSONValue] = ["type": Self.schemaType(writable.flatMap { Self.jsonTypes($0.type) })]
        let elementTypes = writable.flatMap { Self.elementTypes($0.type) }
        // Strict clients reject an array type without `items`.
        if !elementTypes.isEmpty { value["items"] = ["type": Self.schemaType(elementTypes)] }
        let lines = writable.map { "\($0.name) (\(Self.typeName($0.type))): \($0.summary)" }
        return [
            "name": "set",
            "description": .string((["Set a property."] + lines).joined(separator: "\n")),
            "inputSchema": [
                "type": "object",
                "required": ["property", "value"],
                "properties": [
                    "property": ["type": "string", "enum": .array(writable.map { .string($0.name) })],
                    "value": .object(value),
                ],
            ],
            "annotations": ["destructiveHint": false, "idempotentHint": true],
        ]
    }

    /// Every tool but `command` and `set`, which go before `status` and `statistics`. A JSON literal is far smaller in the binary than
    /// building values in code; tests check that it parses.
    static let fixedDefinitions: JSONValue = (try? JSONValue(decoding: Data(fixedDefinitionsJSON.utf8))) ?? .null

    private static let fixedDefinitionsJSON = #"""
    [
      {"name": "load", "description": "Open a file or URL and play it, replacing the current media.",
       "inputSchema": {"type": "object", "required": ["url"], "properties": {
         "url": {"type": "string", "description": "Absolute path (~ allowed), or a URL whose scheme is in playback.schemes"}}},
       "annotations": {"destructiveHint": false}},
      {"name": "play", "description": "Resume playback; restarts from the beginning after the end.",
       "inputSchema": {"type": "object"}, "annotations": {"destructiveHint": false}},
      {"name": "pause", "description": "Pause playback.",
       "inputSchema": {"type": "object"}, "annotations": {"destructiveHint": false, "idempotentHint": true}},
      {"name": "stop", "description": "Unload the media.",
       "inputSchema": {"type": "object"}, "annotations": {"destructiveHint": false, "idempotentHint": true}},
      {"name": "seek", "description": "Seek to seconds from the start, or by seconds if relative; clamped to the media.",
       "inputSchema": {"type": "object", "required": ["seconds"], "properties": {
         "seconds": {"type": "number", "description": "≥ 0; if relative, negative seeks backward"},
         "relative": {"type": "boolean",
                      "description": "Offset from the target of the seek in progress, else the position; repeated seeks add up. Default false"},
         "mode": {"type": "string", "enum": ["exact", "keyframe"],
                  "description": "exact (default) shows the target frame; keyframe is faster"}}},
       "annotations": {"destructiveHint": false}},
      {"name": "status", "description": "Every property, including playback.state, playback.path, and playback.error.",
       "inputSchema": {"type": "object"}, "annotations": {"readOnlyHint": true}},
      {"name": "statistics",
       "description": "Not the status: counters since launch (frames, passes, GPU time in ns; subtract two calls), chosen implementations, video formats.",
       "inputSchema": {"type": "object"}, "annotations": {"readOnlyHint": true}}
    ]
    """#

    /// Runs tool `name` and returns the status afterwards.
    func call(_ name: String, arguments: JSONValue) async throws -> JSONValue {
        switch name {
        case "load":
            // The engine keeps the current media if the file cannot be opened, and plays a new one.
            let url = try Self.mediaURL(arguments["url"]?.string ?? "", schemes: player.value(of: .playbackSchemes))
            try await player.execute(.load, LoadRequest(url))
        // As key bindings and flow -c: command lines through `PlayerAPI.execute(_:)`.
        case "play", "pause", "stop": try await player.execute(InputCommand(name, []))
        case "seek": try await player.execute(Self.seekCommand(arguments))
        case "command":
            let line = arguments["command"]?.string ?? ""
            if let property = Self.changedProperty(line), Self.isProtected(property) {
                throw Failure.invalidArguments("\(property) cannot be changed through MCP")
            }
            try await player.execute(line: line)
        case "set": try set(arguments["property"]?.string ?? "", to: arguments["value"] ?? .null)
        case "status": break
        case "statistics": return statistics
        default: throw Failure.unknownTool(name)
        }
        return status
    }

    /// Every property by name (docs/mcp.md#播放狀態).
    var status: JSONValue {
        var status: [String: JSONValue] = [:]
        for property in player.properties {
            status[property.name] = player.value(ofProperty: property.name).map(Self.json) ?? .null
        }
        return .object(status)
    }

    /// `PlayerAPI.statistics` with its field names (docs/mcp.md#統計); `display` is null before a presenter is attached,
    /// `video` without a video track.
    var statistics: JSONValue {
        let statistics = player.statistics
        let playback = statistics.playback
        let display = statistics.display.map { display -> JSONValue in
            [
                "framesSubmitted": Self.number(display.framesSubmitted),
                "framesSkipped": Self.number(display.framesSkipped),
                "passesEncoded": Self.number(display.passesEncoded),
                "framesRedrawn": Self.number(display.framesRedrawn),
                "lastPassCount": Self.number(display.lastPassCount),
                "maxInFlight": Self.number(display.maxInFlight),
                "lastGPUTime": Self.number(display.lastGPUTime),
                "totalGPUTime": Self.number(display.totalGPUTime),
                "gpuFrames": Self.number(display.gpuFrames),
                "gpuErrors": Self.number(display.gpuErrors),
                "decodedSurfaces": Self.number(display.decodedSurfaces),
                "decodedSurfaceBytes": Self.number(display.decodedSurfaceBytes),
                "maxDecodedSurfaces": Self.number(display.maxDecodedSurfaces),
                "surfaceMismatches": Self.number(display.surfaceMismatches),
            ]
        }
        let sync = statistics.sync
        return [
            "playback": [
                "framesRendered": Self.number(playback.framesRendered),
                "framesDropped": Self.number(playback.framesDropped),
                "framesHidden": Self.number(playback.framesHidden),
                "framesOverflowed": Self.number(playback.framesOverflowed),
                "framesPresented": Self.number(playback.framesPresented),
                "framesLate": Self.number(playback.framesLate),
                "audioUnderruns": Self.number(playback.audioUnderruns),
                "audioOverflowFrames": Self.number(playback.audioOverflowFrames),
                "presentationLatency": Self.number(playback.presentationLatency),
            ],
            "sync": [
                "mode": .string(sync.mode.rawValue),
                "videoSpeed": .number(sync.videoSpeed),
                "audioSpeed": .number(sync.audioSpeed),
                "vsyncsPerFrame": sync.vsyncsPerFrame.map(JSONValue.number) ?? .null,
                "slips": Self.number(sync.slips),
            ],
            "display": display ?? .null,
            "planPassCount": Self.number(statistics.planPassCount),
            "planRedrawPassCount": Self.number(statistics.planRedrawPassCount),
            "components": Self.json(statistics.components),
            "video": statistics.video.map(Self.json) ?? .null,
            "frameSegments": .array(statistics.frameSegments.map(Self.json)),
            "prereadFrames": Self.number(statistics.prereadFrames),
            "nodes": .array(statistics.nodes.map(Self.json)),
        ]
    }

    private static func json(_ components: ActiveComponents) -> JSONValue {
        func id(_ value: String?) -> JSONValue { value.map(JSONValue.string) ?? .null }
        return [
            "mediaSource": id(components.mediaSource),
            "demuxer": id(components.demuxer),
            "videoDecoder": id(components.videoDecoder),
            "audioDecoder": id(components.audioDecoder),
            "audioOutput": id(components.audioOutput),
            "presenter": id(components.presenter),
            "displayRuntime": id(components.displayRuntime),
            "subtitleDecoder": id(components.subtitleDecoder),
            "subtitleRenderer": id(components.subtitleRenderer),
        ]
    }

    /// Enums by their Swift case names, as in docs/mcp.md#統計.
    private static func json(_ video: PlayerStatistics.Video) -> JSONValue {
        let source = video.source
        let output = video.output.map { output -> JSONValue in
            [
                "size": size(output.size),
                "pixelFormat": .string(output.pixelFormat),
                "color": encoded(output.color),
                "sourceColor": encoded(output.sourceColor),
                "toneMapper": output.toneMapper.map(JSONValue.string) ?? .null,
            ]
        }
        return [
            "source": [
                "codec": .string(source.codec.rawValue),
                "profile": source.profile.map(number) ?? .null,
                "size": size(source.size),
                "frameRate": source.frameRate.map { .number($0.perSecond) } ?? .null,
                "chromaFormat": source.chromaFormat.map { .string($0.description) } ?? .null,
                "bitDepth": number(source.bitDepth),
                "chromaBitDepth": source.chromaBitDepth.map(number) ?? .null,
                "color": encoded(source.color),
                "hdr": source.hdr.map(encoded) ?? .null,
            ],
            "pixelFormat": .string(video.pixelFormat),
            "isNativeLayout": .bool(video.isNativeLayout),
            "output": output ?? .null,
        ]
    }

    /// Through the type's own `Encodable` conformance, which the binary has anyway; far smaller than building it here.
    private static func encoded(_ value: any Encodable) -> JSONValue {
        (try? JSONValue(decoding: JSONEncoder().encode(value))) ?? .null
    }

    private static func size(_ size: PixelSize) -> JSONValue {
        ["width": number(size.width), "height": number(size.height)]
    }

    private static func number(_ value: some BinaryInteger) -> JSONValue {
        .number(Double(value))
    }

    private func set(_ property: String, to value: JSONValue) throws {
        let writable = writableProperties.map(\.name)
        guard writable.contains(property) else {
            throw Failure.invalidArguments("property must be one of \(writable.joined(separator: ", "))")
        }
        try player.set(property: property, to: Self.propertyValue(value))
    }

    /// The player decodes numbers to the property's type, so JSON's single number type is enough. Object keys come
    /// sorted: JSON objects have no order.
    private static func propertyValue(_ json: JSONValue) -> PropertyValue {
        switch json {
        case .null: .null
        case .bool(let value): .bool(value)
        case .number(let value): .double(value)
        case .string(let value): .string(value)
        case .array(let elements): .array(elements.map(propertyValue))
        case .object(let members): .object(PropertyObject(members.sorted { $0.key < $1.key }.map { ($0.key, propertyValue($0.value)) }))
        }
    }

    static func json(_ value: PropertyValue) -> JSONValue {
        switch value {
        case .null: .null
        case .bool(let value): .bool(value)
        case .int(let value): .number(Double(value))
        case .double(let value): .number(value)
        case .time(let time): seconds(time)
        case .string(let value): .string(value)
        case .error(let error): error.json
        case .size(let value): size(value)
        case .track(let track): encoded(track)
        case .module(let module): encoded(module)
        case .nodeType(let type): type.json
        case .array(let values): .array(values.map(json))
        case .object(let object): .object(Dictionary(uniqueKeysWithValues: object.members.map { ($0.key, json($0.value)) }))
        }
    }

    /// JSON Schema types; times are seconds.
    static func jsonTypes(_ type: PropertyType) -> [String] {
        switch type {
        case .bool: ["boolean"]
        case .int: ["integer"]
        case .double, .time: ["number"]
        case .string, .choice: ["string"]
        case .error, .size, .track, .module, .nodeType, .object: ["object"]
        case .optional(let wrapped): jsonTypes(wrapped) + ["null"]
        case .array: ["array"]
        }
    }

    /// JSON Schema types of the elements if `type` is an array, else none.
    private static func elementTypes(_ type: PropertyType) -> [String] {
        switch type {
        case .array(let element): jsonTypes(element)
        case .optional(let wrapped): elementTypes(wrapped)
        default: []
        }
    }

    /// For the tool description, e.g. `integer or null`, `array of string`.
    private static func typeName(_ type: PropertyType) -> String {
        switch type {
        case .optional(let wrapped): typeName(wrapped) + " or null"
        case .array(let element): "array of " + typeName(element)
        default: jsonTypes(type).joined(separator: " or ")
        }
    }

    /// A schema's `type`: each of `types` once, in order; a lone one as a string.
    private static func schemaType(_ types: [String]) -> JSONValue {
        var unique: [JSONValue] = []
        for type in types where !unique.contains(.string(type)) {
            unique.append(.string(type))
        }
        return unique.count == 1 ? unique[0] : .array(unique)
    }

    /// `seek <seconds> relative|absolute exact|keyframe`, after checking the JSON types.
    private static func seekCommand(_ arguments: JSONValue) throws(Failure) -> InputCommand {
        var relative = false
        if let value = arguments["relative"] {
            guard case .bool(let flag) = value else { throw .invalidArguments("relative must be a boolean") }
            relative = flag
        }
        // MediaTime holds nanoseconds in Int64.
        guard let seconds = arguments["seconds"]?.number, abs(seconds) < 9e9, relative || seconds >= 0 else {
            throw .invalidArguments(relative ? "seconds must be a number" : "seconds must be a number ≥ 0")
        }
        var mode = SeekMode.exact
        if let value = arguments["mode"] {
            guard let parsed = value.string.flatMap(SeekMode.init(rawValue:)) else { throw .invalidArguments("mode must be exact or keyframe") }
            mode = parsed
        }
        return InputCommand("seek", [String(seconds), relative ? "relative" : "absolute", mode.rawValue])
    }

    /// Absolute paths become file URLs; other URLs need a scheme in `schemes` (`playback.schemes`), so an unsupported
    /// one fails here instead of with an opaque open error.
    static func mediaURL(_ text: String, schemes: [String]) throws(Failure) -> URL {
        if text.hasPrefix("/") || text.hasPrefix("~") {
            return URL(filePath: NSString(string: text).expandingTildeInPath)
        }
        let accepted = schemes.isEmpty
            ? "url must be an absolute path"
            : "url must be an absolute path or a URL with one of these schemes: \(schemes.joined(separator: ", "))"
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased() else { throw .invalidArguments(accepted) }
        guard schemes.contains(scheme) else { throw .invalidArguments("\(scheme) URLs are not supported; \(accepted)") }
        return url
    }

    /// Milliseconds are enough for an agent and keep the JSON short.
    private static func seconds(_ time: MediaTime) -> JSONValue {
        .number((time.seconds * 1000).rounded() / 1000)
    }
}

extension PlayerError {
    /// `code` is stable; `message` is the sentence a user would see.
    var json: JSONValue {
        ["code": .string(code.rawValue), "message": .string(englishMessage), "detail": .string(detail)]
    }
}

@MainActor
extension PlayerNodeType {
    /// Titles in English, as `PlayerError.englishMessage`.
    var json: JSONValue {
        [
            "id": .string(id), "title": .english(title), "runtime": .string(runtime), "addable": .bool(isAddable),
            "parameters": .array(parameters.map { $0.json(files: files[$0.name]) }),
        ]
    }
}

@MainActor
extension NodeParameter {
    /// `kind`: `number` or `integer` (with `minimum` and `maximum`), `boolean`, `choice` (with `choices`), or `file` (the
    /// name of an imported file, with `extensions` and `files`, the names imported).
    func json(files: [String]?) -> JSONValue {
        var object: [String: JSONValue] = ["name": .string(name), "title": .english(title), "default": PlayerTools.json(defaultValue)]
        switch kind {
        case .number(let range, let isInteger):
            object["kind"] = isInteger ? "integer" : "number"
            object["minimum"] = .number(range.lowerBound)
            object["maximum"] = .number(range.upperBound)
        case .bool:
            object["kind"] = "boolean"
        case .choice(let choices):
            object["kind"] = "choice"
            object["choices"] = .array(choices.map(JSONValue.string))
        case .file(let extensions):
            object["kind"] = "file"
            object["extensions"] = .array(extensions.map(JSONValue.string))
            object["files"] = .array((files ?? []).map(JSONValue.string))
        }
        return .object(object)
    }
}

extension JSONValue {
    static func english(_ resource: LocalizedStringResource) -> Self {
        var resource = resource
        resource.locale = Locale(identifier: "en")
        return .string(String(localized: resource))
    }
}

// MARK: Command lines

extension PlayerTools {
    private var commandDefinition: JSONValue {
        let commands = player.commands.map { "\n- \($0.usage): \($0.summary)" }.joined()
        return [
            "name": "command",
            "description": .string("Run a command line as in input.conf and flow -c, e.g. frame-step -1. Commands:\(commands)"),
            "inputSchema": [
                "type": "object",
                "required": ["command"],
                "properties": [
                    "command": ["type": "string", "description": #"<command> [<arguments>…], separated by spaces; "a b" quotes an argument"#],
                ],
            ],
            "annotations": ["destructiveHint": false],
        ]
    }

    /// The property a `set`, `add`, or `cycle` line changes.
    fileprivate static func changedProperty(_ line: String) -> String? {
        guard let command = InputCommand(parsing: line) else { return nil }
        return command.arguments(of: .set)?.property ?? command.arguments(of: .add)?.property ?? command.arguments(of: .cycle)?.property
    }
}

// MARK: Frame Graph statistics

extension PlayerTools {
    fileprivate static func json(_ segment: PlayerStatistics.FrameSegment) -> JSONValue {
        [
            "runtime": .string(segment.runtime),
            "nodes": .array(segment.nodes.map(JSONValue.string)),
            "bypassReason": segment.bypassReason.map(JSONValue.string) ?? .null,
            "outputFrames": number(segment.outputFrames),
            "time": number(segment.time),
            "frameRate": segment.frameRate.map { .number($0.perSecond) } ?? .null,
        ]
    }

    /// `position` is the graph, with the entry of its list (`null` for a module's Display Graph node) and the hook.
    fileprivate static func json(_ node: PlayerStatistics.NodeStatus) -> JSONValue {
        let entry: Int?
        let hook: String?
        switch node.position {
        case .frame(let index):
            (entry, hook) = (index, nil)
        case .display(let name, let index):
            (entry, hook) = (index, name)
        }
        return [
            "id": .string(node.id),
            "position": .string(hook == nil ? "frame" : "display"),
            "entry": entry.map(number) ?? .null,
            "hook": hook.map(JSONValue.string) ?? .null,
            "segment": node.segment.map(number) ?? .null,
            "pass": node.pass.map(number) ?? .null,
            "skippedReason": node.skippedReason.map(JSONValue.string) ?? .null,
            "bypassReason": node.bypassReason.map(JSONValue.string) ?? .null,
            "userShader": node.userShader.map(JSONValue.string) ?? .null,
            "gpuFrames": number(node.gpuFrames),
            "gpuTime": number(node.gpuTime),
            "sharesPass": .bool(node.sharesPass),
        ]
    }
}
