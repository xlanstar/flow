import FlowPlayerAPI
import Foundation

/// Menu titles of `playback.tracks` entries.
enum TrackTitles {
    /// The language's name and the title, e.g. “English – SDH”, or “Track 2” with neither; tracks of `tracks` with the
    /// same name get their number.
    static func title(of track: PlayerTrack, among tracks: [PlayerTrack], locale: Locale) -> String {
        let name = name(of: track, locale: locale)
        let isShared = tracks.contains { $0.kind == track.kind && $0.number != track.number && Self.name(of: $0, locale: locale) == name }
        guard isShared else { return name }
        return String(localized: .flowUI("\(name) (\(track.number))", locale: locale))
    }

    private static func name(of track: PlayerTrack, locale: Locale) -> String {
        // Container codes are ISO 639-2 (“eng”) or BCP 47 (“zh-Hant”); an unknown one shows as is.
        let language = track.language.map { locale.localizedString(forIdentifier: $0) ?? $0 }
        switch (language, track.title) {
        case (let language?, let title?) where title.caseInsensitiveCompare(language) != .orderedSame: return "\(language) – \(title)"
        case (let language?, _): return language
        case (nil, let title?): return title
        case (nil, nil): return String(localized: .flowUI("Track \(track.number)", locale: locale))
        }
    }
}
