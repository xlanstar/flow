@testable import FlowMCP
import FlowController
import FlowMedia
import FlowPlayerAPI
import Foundation
import Testing

/// A `PlayerController` with stub command handlers that record calls and publish like `PlayerSession`.
@MainActor
final class StubPlayer {
    /// The app registers its own properties: MCP serves them like any other, except `mcp.*`.
    static let fullScreen = PropertyKey<Bool>("window.fullscreen")
    static let vocabulary = FrontendVocabulary(properties: [
        PropertyDescriptor(fullScreen, default: false, summary: "Full screen."),
        PropertyDescriptor(PropertyKey<Bool>("mcp.enabled"), default: false, savable: true, summary: "MCP server."),
    ])

    let controller = PlayerController(vocabulary: vocabulary)
    private(set) var loads: [LoadRequest] = []
    private(set) var seeks: [SeekRequest] = []
    private(set) var commands: [String] = []
    var loadError: (any Error)?
    private var pausedToken: ObserverToken?

    init() {
        // As with FileModule only.
        controller.publish(.playbackSchemes, ["file"])
        controller.register(.load) { [unowned self] request in
            let url = request.url
            if let loadError {
                if let failure = loadError as? PlayerError {
                    controller.publish(.playbackPath, nil)
                    controller.publish(.playbackError, failure)
                    controller.publish(.playbackState, .error)
                    controller.emit(.endFile(.error(failure)))
                }
                throw loadError
            }
            loads.append(request)
            controller.publish(.playbackPaused, request.paused)
            controller.publish(.playbackError, nil)
            controller.publish(.playbackPath, url.path(percentEncoded: false))
            controller.publish(.playbackDuration, MediaTime(seconds: 90))
            controller.publish(.playbackPosition, .zero)
            controller.publish(.playbackState, controller.value(of: .playbackPaused) ? .ready : .playing)
            controller.emit(.fileLoaded(url))
        }
        controller.register(.seek) { [unowned self] request in
            try requireMedia()
            seeks.append(request)
            let target = switch request.target {
            case .absolute(let time): time
            case .relative(let offset): controller.value(of: .playbackPosition) + offset
            }
            controller.publish(.playbackPosition, max(target, .zero))
        }
        controller.register(.play) { [unowned self] in
            try requireMedia()
            commands.append("play")
            try controller.set(.playbackPaused, to: false)
        }
        controller.register(.pause) { [unowned self] in
            try requireMedia()
            commands.append("pause")
            try controller.set(.playbackPaused, to: true)
        }
        controller.register(.stop) { [unowned self] in
            commands.append("stop")
            let loaded = controller.value(of: .playbackPath) != nil
            controller.publish(.playbackPath, nil)
            controller.publish(.playbackError, nil)
            controller.publish(.playbackState, .idle)
            if loaded { controller.emit(.endFile(.stopped)) }
        }
        pausedToken = controller.observe(.playbackPaused) { [unowned self] paused in
            guard [.ready, .playing, .paused].contains(controller.value(of: .playbackState)) else { return }
            controller.publish(.playbackState, paused ? .paused : .playing)
        }
    }

    private func requireMedia() throws(PlayerError) {
        guard controller.value(of: .playbackPath) != nil else { throw PlayerError(.notLoaded) }
    }
}

/// Sends one JSON-RPC request and decodes the response.
@MainActor
func rpc(_ handler: MCPHandler, _ method: String, _ params: JSONValue = [:], id: JSONValue = 1) async throws -> JSONValue {
    let request: JSONValue = ["jsonrpc": "2.0", "id": id, "method": .string(method), "params": params]
    let data = try #require(await handler.respond(to: request.encoded()))
    return try JSONValue(decoding: data)
}

/// Calls a tool; returns its text and whether it is a tool error.
@MainActor
func callTool(_ handler: MCPHandler, _ name: String, _ arguments: JSONValue = [:]) async throws -> (text: String, isError: Bool) {
    let response = try await rpc(handler, "tools/call", ["name": .string(name), "arguments": arguments])
    let result = try #require(response["result"])
    guard case .array(let content) = result["content"], let text = content.first?["text"]?.string else {
        Issue.record("no text content in \(response.text)")
        return ("", true)
    }
    return (text, result["isError"]?.bool ?? false)
}
