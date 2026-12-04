public import FlowMedia
public import Foundation

/// A file the welcome window lists: one played before, from the app's playback history.
public struct RecentFile: Identifiable, Equatable, Sendable {
    public let url: URL
    public var lastPlayed: Date
    /// Where opening it resumes; `nil` from the start.
    public var resumePosition: MediaTime?
    public var duration: MediaTime?
    /// Played to the end.
    public var isFinished: Bool
    /// Checked and not found, e.g. moved or deleted; `false` until checked.
    public var isMissing: Bool

    public var id: URL { url }

    public init(
        url: URL,
        lastPlayed: Date,
        resumePosition: MediaTime? = nil,
        duration: MediaTime? = nil,
        isFinished: Bool = false,
        isMissing: Bool = false
    ) {
        self.url = url
        self.lastPlayed = lastPlayed
        self.resumePosition = resumePosition
        self.duration = duration
        self.isFinished = isFinished
        self.isMissing = isMissing
    }

    /// How far it resumes, 0...1; `nil` without a resume point or duration.
    var progress: Double? {
        guard let resumePosition, let duration, duration.seconds > 0 else { return nil }
        return min(resumePosition.seconds / duration.seconds, 1)
    }

    /// What is left after the resume point; `nil` without a resume point or duration.
    var remaining: MediaTime? {
        guard let resumePosition, let duration else { return nil }
        return max(duration - resumePosition, .zero)
    }
}
