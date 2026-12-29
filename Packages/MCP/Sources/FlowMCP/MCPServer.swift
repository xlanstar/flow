import FlowDiagnostics
public import FlowPlayerAPI
import Foundation
import Network
import os

/// MCP server for AI agents at `http://127.0.0.1:<port>/mcp` (Streamable HTTP, docs/architecture/player-api.md#platform-integration).
///
/// ```swift
/// let server = MCPServer(player: player.api)
/// server.start()
/// // claude mcp add --transport http flow http://127.0.0.1:17996/mcp
/// ```
@MainActor
public final class MCPServer {
    /// "FL" in ASCII.
    public static let defaultPort: UInt16 = 17_996

    public let port: UInt16
    private let handler: MCPHandler
    private var task: Task<Void, Never>?

    static let log = FlowLog.logger(module: "FlowMCP")

    public init(player: any PlayerAPI, port: UInt16 = defaultPort) {
        self.port = port
        handler = MCPHandler(player: player)
    }

    /// Listens on loopback only; logs an error if the port is taken.
    public func start() {
        guard task == nil else { return }
        let port = port
        let log = Self.log
        task = Task { [weak self] in
            do {
                let endpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port) ?? .any)
                let listener = try NetworkListener(using: .parameters { TCP() }.localEndpoint(endpoint))
                    .onStateUpdate { _, state in
                        if case .ready = state { log.publish(.default, "listening on 127.0.0.1:\(port)/mcp") }
                    }
                try await listener.run { @MainActor connection in
                    await self?.serve(connection)
                }
            } catch is CancellationError {
                // Stopped.
            } catch {
                log.failure(.error, "port \(port)", error)
            }
        }
    }

    public func stop() {
        task?.cancel()
        task = nil
    }

    /// Stops, returning once the port is free for another server.
    public func stopAndWait() async {
        let task = task
        stop()
        await task?.value
    }

    isolated deinit {
        task?.cancel()
    }

    private func serve(_ connection: NetworkConnection<TCP>) async {
        var buffer = Data()
        do {
            while true {
                let (data, metadata) = try await connection.receive(atMost: 64 * 1024)
                buffer.append(data)
                switch HTTPRequest.parse(buffer) {
                case .incomplete:
                    if metadata.endOfStream { return }
                case .failed(let status):
                    try await connection.send(HTTPResponse(status: status).serialized, endOfStream: true)
                    return
                case .complete(let request):
                    try await connection.send(response(to: request).serialized, endOfStream: true)
                    return
                }
            }
        } catch {
            Self.log.debug("connection: \(String(describing: error), privacy: .public)")
        }
    }

    func response(to request: HTTPRequest) async -> HTTPResponse {
        guard Self.isLocal(request) else { return HTTPResponse(status: .forbidden) }
        guard request.path == "/mcp" else { return HTTPResponse(status: .notFound) }
        // No server-initiated SSE stream (GET) or sessions (DELETE).
        guard request.method == "POST" else { return HTTPResponse(status: .methodNotAllowed, header: ("Allow", "POST")) }
        guard let body = await handler.respond(to: request.body) else { return HTTPResponse(status: .accepted) }
        return HTTPResponse(status: .ok, header: ("Content-Type", "application/json"), body: body)
    }

    /// Blocks DNS rebinding: Host and any Origin must name this machine.
    static func isLocal(_ request: HTTPRequest) -> Bool {
        let names: Set = ["127.0.0.1", "localhost"]
        func isLocalHost(_ url: String) -> Bool {
            URLComponents(string: url)?.host.map { names.contains($0.lowercased()) } ?? false
        }
        guard let host = request.headers["host"], isLocalHost("http://" + host) else { return false }
        return request.headers["origin"].map(isLocalHost) ?? true
    }
}
