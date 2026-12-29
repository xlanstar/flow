import FlowModuleAPI
import Foundation
import Synchronization

/// One HTTP response on its way from URLSession to the thread reading an `HTTPSource` (docs/architecture/modules.md#network).
///
/// The task's delegate queue produces, the reader consumes, without locks (docs/architecture/engine.md#thread-classes): data
/// chunks go through an `SPSCRing`; the response and the end are published once through `phase`. Past `highWater`
/// bytes or three quarters of the ring waiting, the task is suspended until the reader takes them down to `lowWater` and
/// half the ring, so a paused playback does not download the whole file, and a slow link's small chunks do not fill the
/// ring.
// @unchecked: `head` and `failure` are written by the delegate queue before `phase` publishes them (releasing), and read
// by the reader only after it loads `phase` (acquiring); the rest are atomics or `let`.
final class HTTPResponseStream: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Phase: UInt8, Comparable {
        case waiting
        /// `head` is set; chunks follow.
        case receiving
        /// Every chunk is in the ring.
        case finished
        /// `failure` is set; chunks before it are still in the ring.
        case failed

        static func < (lhs: Phase, rhs: Phase) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// What the response says about its body.
    struct Head: Equatable {
        /// Offset of the body's first byte in the resource.
        var start: Int64
        /// The resource's size; `nil` if unknown.
        var length: Int64?
        /// The server answers range requests.
        var acceptsRanges: Bool
    }

    /// Chunks the ring holds; URLSession delivers up to about 64 KB each.
    static let chunkCapacity = 4096

    /// The offset the request asked for.
    let requested: Int64
    private let highWater: Int
    private let lowWater: Int
    private let credential: URLCredential?
    private let wakeup: SourceWakeup
    private let chunks = SPSCRing<Data>(capacity: chunkCapacity)
    private let queuedBytes = Atomic<Int>(0)
    private let suspended = Atomic<Bool>(false)
    private let published = Atomic<UInt8>(Phase.waiting.rawValue)
    private var publishedHead: Head?
    private var publishedFailure: HTTPSourceError?

    init(requested: Int64, highWater: Int, lowWater: Int, credential: URLCredential? = nil, wakeup: SourceWakeup) {
        self.requested = requested
        self.highWater = highWater
        self.lowWater = lowWater
        self.credential = credential
        self.wakeup = wakeup
    }

    // MARK: Reader

    var phase: Phase { Phase(rawValue: published.load(ordering: .acquiring)).unsafelyUnwrapped }

    /// Set from `receiving` on; also with `finished` for an empty body past the end.
    var head: Head? { phase >= .receiving ? publishedHead : nil }

    /// Set once `failed`.
    var failure: HTTPSourceError? { phase == .failed ? publishedFailure : nil }

    /// A chunk is waiting.
    var hasChunk: Bool { !chunks.isEmpty }

    /// The oldest chunk; resumes `task` once the reader has taken the backlog down.
    func takeChunk(resuming task: URLSessionDataTask) -> Data? {
        guard let chunk = chunks.pop() else { return nil }
        queuedBytes.subtract(chunk.count, ordering: .sequentiallyConsistent)
        if isDrained, suspended.load(ordering: .sequentiallyConsistent), suspended.exchange(false, ordering: .sequentiallyConsistent) {
            task.resume()
        }
        return chunk
    }

    /// Enough waits for the reader to suspend the request.
    private var isBacklogged: Bool {
        queuedBytes.load(ordering: .sequentiallyConsistent) >= highWater || chunks.count >= Self.chunkCapacity * 3 / 4
    }

    /// Little enough waits to resume it.
    private var isDrained: Bool {
        queuedBytes.load(ordering: .sequentiallyConsistent) < lowWater && chunks.count < Self.chunkCapacity / 2
    }

    // MARK: Delegate queue

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        switch Self.head(of: response, requested: requested) {
        case .success(let head):
            publishedHead = head
            publish(.receiving)
            completionHandler(.allow)
        case .failure(.status(416)):
            // Nothing at or past the end: an empty body.
            publishedHead = Head(start: requested, length: Self.length(in: response), acceptsRanges: true)
            publish(.finished)
            completionHandler(.cancel)
        case .failure(let error):
            fail(error)
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard phase == .receiving else { return }
        guard chunks.push(data) else {
            fail(.overflow)
            dataTask.cancel()
            return
        }
        queuedBytes.add(data.count, ordering: .sequentiallyConsistent)
        wakeup.signal()
        guard isBacklogged, !suspended.load(ordering: .relaxed) else { return }
        dataTask.suspend()
        // Then checks the reader did not take the backlog down meanwhile, missing `suspended` (as in `SourceWakeup`).
        suspended.store(true, ordering: .sequentiallyConsistent)
        if isDrained, suspended.exchange(false, ordering: .sequentiallyConsistent) {
            dataTask.resume()
        }
    }

    /// Answers a server's request for a user and password once with `credential`; a second request means they are wrong,
    /// and its 401 then fails the request.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let asksForUser = [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest, NSURLAuthenticationMethodNTLM]
            .contains(challenge.protectionSpace.authenticationMethod)
        guard asksForUser, let credential, challenge.previousFailureCount == 0 else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        completionHandler(.useCredential, credential)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard phase < .finished else { return }
        if let error {
            fail(HTTPSourceError(error))
        } else if phase == .waiting {
            fail(.transport(URLError(.badServerResponse)))
        } else {
            publish(.finished)
        }
    }

    private func fail(_ error: HTTPSourceError) {
        publishedFailure = error
        publish(.failed)
    }

    private func publish(_ phase: Phase) {
        published.store(phase.rawValue, ordering: .releasing)
        wakeup.signal()
    }

    // MARK: Response

    /// 206 with `Content-Range`, or 200 for the whole resource.
    static func head(of response: URLResponse, requested: Int64) -> Result<Head, HTTPSourceError> {
        guard let response = response as? HTTPURLResponse else { return .failure(.transport(URLError(.badServerResponse))) }
        switch response.statusCode {
        case 206:
            guard let range = response.value(forHTTPHeaderField: "Content-Range").flatMap(ContentRange.init) else {
                return .failure(.transport(URLError(.badServerResponse)))
            }
            guard range.start == requested else { return .failure(.unexpectedRange(requested: requested, start: range.start)) }
            return .success(Head(start: range.start, length: range.length, acceptsRanges: true))
        case 200:
            let acceptsRanges = response.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased().contains("bytes") ?? false
            return .success(Head(start: 0, length: response.expectedContentLength >= 0 ? response.expectedContentLength : nil, acceptsRanges: acceptsRanges))
        default:
            return .failure(.status(response.statusCode))
        }
    }

    /// The `*/length` of a 416's `Content-Range`.
    private static func length(in response: URLResponse) -> Int64? {
        (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Range").flatMap(ContentRange.init)?.length
    }
}

/// `Content-Range: bytes <start>-<end>/<length>`, or `bytes */<length>`; the length may be `*`.
struct ContentRange: Equatable {
    var start: Int64
    var length: Int64?

    init?(_ value: String) {
        let value = value.trimmingCharacters(in: .whitespaces)
        guard value.lowercased().hasPrefix("bytes ") else { return nil }
        let parts = value.dropFirst("bytes ".count).split(separator: "/", maxSplits: 1)
        guard parts.count == 2 else { return nil }
        length = parts[1] == "*" ? nil : Int64(parts[1])
        if parts[1] != "*", length == nil { return nil }
        if parts[0] == "*" {
            start = length ?? 0
        } else {
            guard let start = parts[0].split(separator: "-").first.flatMap({ Int64($0) }) else { return nil }
            self.start = start
        }
    }
}
