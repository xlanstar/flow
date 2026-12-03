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
        case .cannotOpen(let url, let reasons):
            self.init(.cannotOpen, detail: ([url.playbackPath] + reasons).joined(separator: "; "))
        case .unsupportedContainer:
            self.init(.unsupportedFormat, detail: "no demuxer accepts the media")
        case .noPlayableTrack(let reasons):
            self.init(.noPlayableTrack, detail: reasons.joined(separator: "; "))
        case .notLoaded:
            self.init(.notLoaded)
        case .demuxFailed(let message):
            self.init(.readFailed, detail: message)
        case .shutDown:
            self.init(.shutDown)
        case .allCandidatesFailed(let kind, let reasons):
            self.init(kind.failureCode, detail: reasons.isEmpty ? "no \(kind)" : "\(kind): " + reasons.joined(separator: "; "))
        }
    }
}

extension ComponentKind {
    /// The code when every candidate fails. Audio outputs fail a load only for audio alone, which then has no playable
    /// track (docs/codecs.md#播放規則).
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
