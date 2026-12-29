import FlowComponents
import FlowPlayerAPI
import Foundation

extension PlayerError {
    /// The error a command throws or `playback.error` holds for `error`; `fallback` codes errors the engine does not
    /// know, e.g. a display runtime's.
    init(_ error: any Error, fallback: Code = .internal) {
        switch error {
        case let error as PlayerError:
            self = error
        case let error as EngineError:
            self.init(engine: error)
        default:
            self.init(fallback, detail: String(describing: error))
        }
    }

    init(engine error: EngineError) {
        switch error {
        case .cannotOpen(let url, let reasons, let failureReason):
            self.init(.cannotOpen, detail: ([url.playbackPath] + reasons).joined(separator: "; "), failureReason: failureReason)
        case .unsupportedContainer:
            self.init(.unsupportedFormat, detail: "no demuxer accepts the media")
        case .noPlayableTrack(let reasons):
            self.init(.noPlayableTrack, detail: reasons.joined(separator: "; "))
        case .notLoaded:
            self.init(.notLoaded)
        case .notSeekable:
            self.init(.notSeekable)
        case .demuxFailed(let message, let failureReason):
            self.init(.readFailed, detail: message, failureReason: failureReason)
        case .shutDown:
            self.init(.shutDown)
        case .allCandidatesFailed(let kind, let reasons):
            self.init(kind.failureCode, detail: reasons.isEmpty ? "no \(kind)" : "\(kind): " + reasons.joined(separator: "; "))
        }
    }
}

extension PlayerError {
    /// `error`'s description in the app's language if it has one (`LocalizedError`, e.g. a network source's `URLError`),
    /// for `failureReason`; errors that only describe themselves in English have none.
    static func failureReason(of error: any Error) -> String? {
        (error as? any LocalizedError)?.errorDescription
    }
}

extension ComponentKind {
    /// The code when every candidate fails. Audio outputs fail a load only for audio alone, which then has no playable
    /// track (docs/codecs.md#playback-rules).
    var failureCode: PlayerError.Code {
        switch self {
        case .mediaSource: .cannotOpen
        case .demuxer: .unsupportedFormat
        case .videoDecoder, .audioDecoder, .subtitleDecoder, .subtitleRenderer: .decodeFailed
        case .audioOutput: .noPlayableTrack
        case .presenter, .displayRuntime, .imageRenderer: .displayFailed
        }
    }
}
