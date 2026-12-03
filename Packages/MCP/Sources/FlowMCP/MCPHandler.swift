import FlowPlayerAPI
import Foundation

/// MCP JSON-RPC: lifecycle, ping, and tools.
@MainActor
final class MCPHandler {
    /// Newest first; Streamable HTTP starts at 2025-03-26.
    static let protocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26"]

    private let tools: PlayerTools

    init(player: any PlayerAPI) {
        tools = PlayerTools(player: player)
    }

    /// Response to one JSON-RPC message; `nil` for notifications and client responses (HTTP 202).
    func respond(to body: Data) async -> Data? {
        guard let message = try? JSONValue(decoding: body) else {
            return Self.error(id: .null, code: -32_700, "Parse error").encoded()
        }
        guard case .object = message, message["jsonrpc"] == "2.0" else {
            return Self.error(id: .null, code: -32_600, "Invalid request").encoded()
        }
        guard let method = message["method"]?.string else {
            // A response to a server request; this server sends none.
            return message["result"] != nil || message["error"] != nil ? nil : Self.error(id: .null, code: -32_600, "Invalid request").encoded()
        }
        guard let id = message["id"] else { return nil }
        do {
            let result = try await handle(method, params: message["params"] ?? [:])
            return JSONValue.object(["jsonrpc": "2.0", "id": id, "result": result]).encoded()
        } catch {
            return Self.error(id: id, code: error.code, error.message).encoded()
        }
    }

    private func handle(_ method: String, params: JSONValue) async throws(RPCError) -> JSONValue {
        switch method {
        case "initialize":
            let requested = params["protocolVersion"]?.string
            let version = requested.flatMap { Self.protocolVersions.contains($0) ? $0 : nil } ?? Self.protocolVersions[0]
            let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
            return [
                "protocolVersion": .string(version),
                "capabilities": ["tools": [:]],
                "serverInfo": ["name": "flow", "title": "Flow", "version": .string(appVersion)],
                "instructions": "Controls the Flow video player. Every tool but statistics returns the playback status; times are in seconds.",
            ]
        case "ping":
            return [:]
        case "tools/list":
            return ["tools": tools.definitions]
        case "tools/call":
            guard let name = params["name"]?.string else { throw RPCError(code: -32_602, message: "Missing tool name") }
            do {
                let result = try await tools.call(name, arguments: params["arguments"] ?? [:])
                return Self.toolResult(result.text, isError: false)
            } catch PlayerTools.Failure.unknownTool(let name) {
                throw RPCError(code: -32_602, message: "Unknown tool: \(name)")
            } catch {
                return Self.toolResult(Self.describe(error), isError: true)
            }
        default:
            throw RPCError(code: -32_601, message: "Method not found: \(method)")
        }
    }

    private static func toolResult(_ text: String, isError: Bool) -> JSONValue {
        ["content": [["type": "text", "text": .string(text)]], "isError": .bool(isError)]
    }

    private static func error(id: JSONValue, code: Int, _ message: String) -> JSONValue {
        ["jsonrpc": "2.0", "id": id, "error": ["code": .number(Double(code)), "message": .string(message)]]
    }

    private static func describe(_ error: any Error) -> String {
        if case PlayerTools.Failure.invalidArguments(let message) = error { return message }
        return failureMessage(for: error)
    }
}

private struct RPCError: Error {
    let code: Int
    let message: String
}
