public import Foundation

/// A `flow://open` link: media for Flow to open and how (docs/cli.md#url-scheme).
///
/// ```swift
/// let link = OpenRequest(media: URL(filePath: "/Movies/clip.mkv"), start: 90).url
/// // flow://open?url=file%3A%2F%2F%2FMovies%2Fclip.mkv&start=90.0
/// ```
public struct OpenRequest: Sendable, Equatable {
    public static let scheme = "flow"

    /// A file, or a URL whose scheme is in `playback.schemes`.
    public var media: URL
    /// Seconds from the start; `nil` resumes from the playback history.
    public var start: Double?
    /// Stops at the first frame.
    public var paused: Bool
    public var fullScreen: Bool

    public init(media: URL, start: Double? = nil, paused: Bool = false, fullScreen: Bool = false) {
        self.media = media
        self.start = start
        self.paused = paused
        self.fullScreen = fullScreen
    }

    /// `nil` unless `url` is a `flow://open` link with an absolute `url`. Invalid and unknown parameters are ignored.
    public init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme, url.host()?.lowercased() == "open",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        else { return nil }
        func value(_ name: String) -> String? {
            items.last { $0.name == name }?.value
        }
        guard let text = value("url"), let media = URL(string: text), media.scheme != nil else { return nil }
        self.media = media
        start = value("start").flatMap(Double.init).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        paused = value("pause").map(Self.isTrue) ?? false
        fullScreen = value("fullscreen").map(Self.isTrue) ?? false
    }

    /// The `flow://open` link.
    public var url: URL {
        var items = [(name: "url", value: media.absoluteString)]
        if let start { items.append(("start", String(start))) }
        if paused { items.append(("pause", "1")) }
        if fullScreen { items.append(("fullscreen", "1")) }
        // Unreserved characters only: `&`, `=`, and `+` in the media URL would otherwise split or change the query.
        let query = items.map { "\($0.name)=\($0.value.addingPercentEncoding(withAllowedCharacters: Self.unreserved) ?? "")" }
        guard let url = URL(string: "\(Self.scheme)://open?\(query.joined(separator: "&"))") else {
            preconditionFailure("an encoded query is a valid URL")
        }
        return url
    }

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    private static func isTrue(_ value: String) -> Bool {
        ["1", "true", "yes"].contains(value.lowercased())
    }
}
