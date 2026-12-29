public import Foundation

/// A load or playback failure: a stable code and an English detail (docs/architecture/player-api.md#errors).
///
/// `localizedDescription` is a localized sentence for users, chosen by `code`, and `failureReason` the system's reason
/// when one is known; `detail` is for logs and bug reports.
public struct PlayerError: Error, Sendable, Equatable {
    /// Stable across releases; automation may match on `rawValue`.
    public enum Code: String, Sendable, Hashable, CaseIterable {
        /// No media source opened the URL: missing file, no permission, or an unsupported scheme.
        case cannotOpen
        /// No demuxer recognized the media.
        case unsupportedFormat
        /// Neither the video nor the audio track can be decoded.
        case noPlayableTrack
        /// Reading the media failed during playback.
        case readFailed
        /// Every decoder failed during playback.
        case decodeFailed
        /// The video cannot be presented.
        case displayFailed
        /// The command needs loaded media.
        case notLoaded
        /// A seek or a backward frame step in media whose position cannot change (`playback.seekable`).
        case notSeekable
        /// The player is shutting down.
        case shutDown
        /// Anything else; see `detail`.
        case `internal`
    }

    public var code: Code
    /// Technical detail in English, e.g. the components that failed; not localized.
    public var detail: String
    /// Why, in the app's language, as the system words it (e.g. a `URLError`'s description); `nil` when nothing more
    /// precise than `code` is known.
    public var failureReason: String?

    public init(_ code: Code, detail: String = "", failureReason: String? = nil) {
        self.code = code
        self.detail = detail
        self.failureReason = failureReason
    }
}

extension PlayerError.Code {
    /// The sentence for users, in the app's language (docs/architecture/player-api.md#localization).
    ///
    /// Set `locale` to read it in another language; MCP reports it in English.
    public var message: LocalizedStringResource {
        switch self {
        case .cannotOpen: LocalizedStringResource("The file can’t be opened.", bundle: #bundle)
        case .unsupportedFormat: LocalizedStringResource("The file format isn’t supported.", bundle: #bundle)
        case .noPlayableTrack: LocalizedStringResource("The file has no video or audio that Flow can play.", bundle: #bundle)
        case .readFailed: LocalizedStringResource("Reading the file failed.", bundle: #bundle)
        case .decodeFailed: LocalizedStringResource("Decoding the file failed.", bundle: #bundle)
        case .displayFailed: LocalizedStringResource("The video can’t be displayed.", bundle: #bundle)
        case .notLoaded: LocalizedStringResource("No file is open.", bundle: #bundle)
        case .notSeekable: LocalizedStringResource("The playback position of this file can’t be changed.", bundle: #bundle)
        case .shutDown: LocalizedStringResource("Flow is quitting.", bundle: #bundle)
        case .internal: LocalizedStringResource("An internal error occurred.", bundle: #bundle)
        }
    }
}

extension PlayerError {
    /// `code.message` in English whatever the app's language, for automation and logs.
    public var englishMessage: String {
        var message = code.message
        message.locale = Locale(identifier: "en")
        return String(localized: message)
    }
}

extension PlayerError: LocalizedError {
    /// `code.message` in the app's language.
    public var errorDescription: String? { String(localized: code.message) }
}
