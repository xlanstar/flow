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
        /// Never answers, until the task is cancelled.
        var hangs = false
    }

    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GitHubStub.self]
        return URLSession(configuration: configuration)
    }()

    private static let routes = Mutex<[URL: Response]>([:])
    private static let requestCounts = Mutex<[URL: Int]>([:])
    private static let accepts = Mutex<[URL: String]>([:])

    static func route(_ url: URL, _ response: Response) {
        routes.withLock { $0[url] = response }
    }

    static func requested(_ url: URL) -> Bool {
        requests(of: url) > 0
    }

    static func requests(of url: URL) -> Int {
        requestCounts.withLock { $0[url, default: 0] }
    }

    /// The `Accept` header of the last request for `url`.
    static func accept(of url: URL) -> String? {
        accepts.withLock { $0[url] }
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
        Self.requestCounts.withLock { $0[url, default: 0] += 1 }
        Self.accepts.withLock { $0[url] = request.value(forHTTPHeaderField: "Accept") }
        let response = Self.routes.withLock { $0[url] } ?? Response(status: 599)
        if let failure = response.failure {
            client?.urlProtocol(self, didFailWithError: URLError(failure))
            return
        }
        guard !response.hangs,
              let http = HTTPURLResponse(url: url, statusCode: response.status, httpVersion: "HTTP/1.1", headerFields: nil) else { return }
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: response.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
