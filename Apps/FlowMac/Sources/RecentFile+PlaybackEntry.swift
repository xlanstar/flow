import FlowLibrary
import FlowUI
import Foundation

extension RecentFile {
    /// `nil` if its `playback.path` is neither a file path nor a URL.
    init?(_ entry: PlaybackEntry) {
        guard let url = entry.path.hasPrefix("/") ? URL(filePath: entry.path) : URL(string: entry.path) else { return nil }
        self.init(
            url: url,
            lastPlayed: entry.lastPlayed,
            resumePosition: entry.resumePosition,
            duration: entry.duration,
            isFinished: entry.position == nil
        )
    }
}
