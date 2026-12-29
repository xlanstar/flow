import FlowMedia

/// When a file resumes where it stopped (docs/settings.md#playback-history): without asking, as mpv and IINA do; not after only
/// a few seconds, nor near the end (credits), where it starts over instead.
enum ResumePolicy {
    /// Positions before this start from the beginning.
    static let minimumPosition = 5.0
    /// Positions this close to the end start from the beginning: the larger of the two.
    static let endFraction = 0.05
    static let minimumEnd = 10.0

    /// `position` if it resumes, else `nil`.
    static func start(at position: MediaTime?, duration: MediaTime?) -> MediaTime? {
        guard let position, position.seconds >= minimumPosition else { return nil }
        if let duration {
            let remaining = duration.seconds - position.seconds
            guard remaining > max(minimumEnd, duration.seconds * endFraction) else { return nil }
        }
        return position
    }
}
