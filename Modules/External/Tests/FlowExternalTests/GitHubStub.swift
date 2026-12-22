import Foundation
import Synchronization

/// Answers `session`'s requests from routes by URL, without the network. A URL without a route gets 599, so a request
/// no test expects fails it.
final class GitHubStub: URLProtocol {
    struct Response: Sendable {
        var status = 200
        var body = Data()
        /// Fails with this instead of answering.
        var failure: URLError.Code?
        /// Sends a `Content-Length`, which a download's progress needs for its total.
        var declaresLength = false
        /// Sends the body in this many pieces, `pieceInterval` apart, as a slow download.
        var pieces = 1
        /// Never finishes after the body, until the task is cancelled.
        var hangs = false
        var headers: [String: String] = [:]

        static let pieceInterval = Duration.milliseconds(20)
    }

    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GitHubStub.self]
        return URLSession(configuration: configuration)
    }()

    private static let routes = Mutex<[URL: Response]>([:])
    private static let received = Mutex<[URL: [URLRequest]]>([:])

    static func route(_ url: URL, _ response: Response) {
        routes.withLock { $0[url] = response }
    }

    static func requests(of url: URL) -> [URLRequest] {
        received.withLock { $0[url] ?? [] }
    }

    /// The header `name` of the last request for `url`.
    static func header(_ name: String, of url: URL) -> String? {
        requests(of: url).last?.value(forHTTPHeaderField: name)
    }

    /// A release in the GitHub REST API's answer, with `assets` each downloaded from `…/releases/download/<tag>/<name>`.
    static func release(
        of repository: String, tag: String, assets: [String], draft: Bool = false, prerelease: Bool = false
    ) -> [String: any Sendable] {
        let assets = assets.map { ["name": $0, "browser_download_url": "https://github.com/\(repository)/releases/download/\(tag)/\($0)"] }
        return ["tag_name": tag, "draft": draft, "prerelease": prerelease, "assets": assets]
    }

    override static func canInit(with request: URLRequest) -> Bool {
        true
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else { return }
        Self.received.withLock { $0[url, default: []].append(request) }
        let response = Self.routes.withLock { $0[url] } ?? Response(status: 599)
        if let failure = response.failure {
            client?.urlProtocol(self, didFailWithError: URLError(failure))
            return
        }
        let headers = response.headers.merging(response.declaresLength ? ["Content-Length": "\(response.body.count)"] : [:]) { $1 }
        guard let http = HTTPURLResponse(url: url, statusCode: response.status, httpVersion: "HTTP/1.1", headerFields: headers) else { return }
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        let pieceSize = max(1, (response.body.count + response.pieces - 1) / response.pieces)
        for start in stride(from: 0, to: response.body.count, by: pieceSize) {
            // On the loading thread, which the client's calls must come from.
            if start > 0 { Thread.sleep(forTimeInterval: TimeInterval(Response.pieceInterval / .seconds(1))) }
            client?.urlProtocol(self, didLoad: response.body.subdata(in: start..<min(start + pieceSize, response.body.count)))
        }
        guard !response.hangs else { return }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
