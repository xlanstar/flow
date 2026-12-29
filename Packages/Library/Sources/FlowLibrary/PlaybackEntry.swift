public import FlowMedia
public import FlowPlayerAPI
public import Foundation

/// What Flow remembers of one file (docs/settings.md#playback-history): where to resume and the file's own adjustments.
public struct PlaybackEntry: Sendable, Equatable {
    /// `playback.path`: the file path, or the URL if not a file.
    public var path: String
    /// Where playback stopped; `nil` once it played to the end.
    public var position: MediaTime?
    public var duration: MediaTime?
    /// Per-file overrides (`FlowPlayer.replaceFileOverrides`): savable properties by name.
    public var overrides: [String: PropertyValue]
    public var lastPlayed: Date

    public init(
        path: String,
        position: MediaTime? = nil,
        duration: MediaTime? = nil,
        overrides: [String: PropertyValue] = [:],
        lastPlayed: Date = .now
    ) {
        self.path = path
        self.position = position
        self.duration = duration
        self.overrides = overrides
        self.lastPlayed = lastPlayed
    }

    /// Where opening the file starts (`ResumePolicy`); `nil` from the beginning.
    public var resumePosition: MediaTime? {
        ResumePolicy.start(at: position, duration: duration)
    }
}
