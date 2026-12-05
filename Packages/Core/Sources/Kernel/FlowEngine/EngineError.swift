import FlowComponents
import FlowPlayerAPI
import Foundation

/// Why the engine failed; commands and `PlayerSession.attach` report it as a `PlayerError`.
enum EngineError: Error, Sendable, Equatable {
    /// No `MediaSourceFactory` opened the URL; `reasons` lists each factory's error, `failureReason` is the first one's
    /// in the app's language (`PlayerError.failureReason`).
    case cannotOpen(URL, reasons: [String], failureReason: String?)
    /// No demuxer accepted the source.
    case unsupportedContainer
    /// Neither a playable video nor audio track; `reasons` lists why each track has no decoder (`"kind: id: reason"`).
    case noPlayableTrack(reasons: [String])
    case notLoaded
    /// A seek in media whose demuxer cannot reposition (`Demuxer.isSeekable`).
    case notSeekable
    /// The demuxer failed while reading or seeking; `failureReason` as in `cannotOpen`.
    case demuxFailed(String, failureReason: String?)
    /// `PlayerSession.shutdown()` was called.
    case shutDown
    /// Every candidate failed or declined; `reasons` lists them in order (`ComponentSelector`).
    case allCandidatesFailed(kind: ComponentKind, reasons: [String])
}

extension EngineError: CustomStringConvertible {
    /// The `PlayerError` detail, e.g. when a presenter fails because no display runtime takes it.
    var description: String {
        let error = PlayerError(engine: self)
        return error.detail.isEmpty ? error.code.rawValue : error.detail
    }

    /// `"kind: id: reason"` for each reason in `self`.
    var listedReasons: [String] {
        guard case .allCandidatesFailed(let kind, let reasons) = self else { return [description] }
        return reasons.isEmpty ? ["no \(kind)"] : reasons.map { "\(kind): \($0)" }
    }
}
