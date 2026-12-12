import Foundation
import Synchronization

/// Tells the main actor a download's bytes received and expected (`nil` while unknown), at most every `interval` and once
/// complete, so the last shows all of a known total. The async `URLSession.download(for:delegate:)` sends no
/// `didWriteData`, so this observes the task it creates.
final class DownloadProgressReporter: NSObject, URLSessionTaskDelegate, Sendable {
    static let interval = Duration.milliseconds(100)

    private struct State {
        /// Kept while the task runs: the session keeps its delegate until then.
        var observation: NSKeyValueObservation?
        var reported: ContinuousClock.Instant?
    }

    private let report: @MainActor (Int64, Int64?) -> Void
    private let state = Mutex(State())

    init(_ report: @escaping @MainActor (Int64, Int64?) -> Void) {
        self.report = report
    }

    func urlSession(_: URLSession, didCreateTask task: URLSessionTask) {
        let observation = task.observe(\.countOfBytesReceived) { [weak self] task, _ in
            self?.received(task.countOfBytesReceived, of: task.countOfBytesExpectedToReceive)
        }
        state.withLock { $0.observation = observation }
    }

    private func received(_ received: Int64, of expected: Int64) {
        let now = ContinuousClock.now
        let isDue = state.withLock { state in
            if received != expected, let reported = state.reported, now - reported < Self.interval { return false }
            state.reported = now
            return true
        }
        guard isDue else { return }
        // `NSURLSessionTransferSizeUnknown`, or no response yet.
        let total = expected > 0 ? expected : nil
        Task { @MainActor [report] in report(received, total) }
    }
}
