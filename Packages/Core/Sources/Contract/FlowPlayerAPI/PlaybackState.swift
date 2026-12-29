/// `playback.state` (docs/architecture/engine.md#state-machine-and-seeking).
public enum PlaybackState: String, Sendable, Hashable, CaseIterable {
    /// Nothing loaded.
    case idle
    case loading
    /// Loaded and showing the first frame; not yet played.
    case ready
    case playing
    case paused
    case seeking
    /// Played to the end; the last frame stays.
    case ended
    /// Loading or playback failed; `playback.error` holds why.
    case error
}
