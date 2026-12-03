@testable import FlowMCP
import Foundation
import Testing

struct HTTPTests {
    @Test func parsesRequest() {
        let raw = "POST /mcp?x=1 HTTP/1.1\r\nHost: 127.0.0.1:17996\r\nCONTENT-LENGTH: 4\r\n\r\nbody"
        guard case .complete(let request) = HTTPRequest.parse(Data(raw.utf8)) else {
            Issue.record("not parsed")
            return
        }
        #expect(request.method == "POST")
        #expect(request.path == "/mcp")
        #expect(request.headers == ["host": "127.0.0.1:17996", "content-length": "4"])
        #expect(request.body == Data("body".utf8))
    }

    @Test(arguments: ["POST /mcp HTTP/1.1\r\nHost: localhost\r\n", "POST /mcp HTTP/1.1\r\nContent-Length: 10\r\n\r\nshort"])
    func waitsForHeadersAndBody(raw: String) {
        guard case .incomplete = HTTPRequest.parse(Data(raw.utf8)) else {
            Issue.record("expected incomplete")
            return
        }
    }

    @Test(arguments: [
        ("GARBAGE\r\n\r\n", HTTPStatus.badRequest),
        ("POST /mcp HTTP/1.1\r\nno colon\r\n\r\n", .badRequest),
        ("POST /mcp HTTP/1.1\r\nContent-Length: -1\r\n\r\n", .badRequest),
        ("POST /mcp HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n", .lengthRequired),
        ("POST /mcp HTTP/1.1\r\nContent-Length: 2000000\r\n\r\n", .contentTooLarge),
        ("POST /mcp HTTP/1.1\r\nX: " + String(repeating: "a", count: 20_000), .contentTooLarge),
    ])
    func rejectsMalformedRequests(raw: String, status: HTTPStatus) {
        guard case .failed(let failure) = HTTPRequest.parse(Data(raw.utf8)) else {
            Issue.record("expected failure")
            return
        }
        #expect(failure == status)
    }

    @Test func serializesResponse() {
        let response = HTTPResponse(status: .ok, header: ("Content-Type", "application/json"), body: Data("{}".utf8))
        let expected = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"
        #expect(String(decoding: response.serialized, as: UTF8.self) == expected)
    }
}

@MainActor
struct MCPServerTests {
    let stub = StubPlayer()

    private func post(_ body: String, headers: [String: String] = ["host": "127.0.0.1:17996"], method: String = "POST",
                      path: String = "/mcp") async -> HTTPResponse {
        let server = MCPServer(player: stub.controller)
        return await server.response(to: HTTPRequest(method: method, path: path, headers: headers, body: Data(body.utf8)))
    }

    @Test func answersRequests() async throws {
        let response = await post(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#)
        #expect(response.status == .ok)
        #expect(response.header?.value == "application/json")
        #expect(try JSONValue(decoding: response.body)["result"] == [:])
    }

    @Test func acceptsNotifications() async {
        #expect(await post(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#).status == .accepted)
    }

    @Test(arguments: [
        (["host": "127.0.0.1:17996", "origin": "http://localhost:3000"], HTTPStatus.ok),
        (["host": "localhost"], .ok),
        (["host": "evil.example:17996"], .forbidden),
        (["host": "127.0.0.1:17996", "origin": "https://evil.example"], .forbidden),
        (["host": "127.0.0.1:17996", "origin": "null"], .forbidden),
        ([:], .forbidden),
    ])
    func allowsOnlyLocalHostAndOrigin(headers: [String: String], status: HTTPStatus) async {
        #expect(await post(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#, headers: headers).status == status)
    }

    @Test func rejectsOtherRoutes() async {
        let get = await post("", method: "GET")
        #expect(get.status == .methodNotAllowed)
        #expect(get.header?.name == "Allow" && get.header?.value == "POST")
        #expect(await post("", path: "/").status == .notFound)
    }

    @Test func servesOverLoopback() async throws {
        let port = UInt16.random(in: 40_000...60_000)
        let server = MCPServer(player: stub.controller, port: port)
        server.start()
        defer { server.stop() }
        #expect(try await status(port: port))
    }

    /// The app moves the server when `mcp.enabled` or `mcp.port` changes; a new one may reuse the port.
    @Test func portIsFreeAfterStopAndWait() async throws {
        let port = UInt16.random(in: 40_000...60_000)
        let first = MCPServer(player: stub.controller, port: port)
        first.start()
        #expect(try await status(port: port))
        await first.stopAndWait()
        let second = MCPServer(player: stub.controller, port: port)
        second.start()
        defer { second.stop() }
        #expect(try await status(port: port))
    }

    /// Calls `status` until the listener is ready; whether the call succeeded.
    private func status(port: UInt16) async throws -> Bool {
        let url = try #require(URL(string: "http://127.0.0.1:\(port)/mcp"))
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"status"}}"#.utf8)
        // The listener becomes ready asynchronously.
        var reply: (Data, URLResponse)?
        for _ in 0..<50 where reply == nil {
            reply = try? await URLSession.shared.data(for: request)
            if reply == nil { try await Task.sleep(for: .milliseconds(20)) }
        }
        let (data, response) = try #require(reply)
        return try (response as? HTTPURLResponse)?.statusCode == 200 && JSONValue(decoding: data)["result"]?["isError"] == false
    }
}
