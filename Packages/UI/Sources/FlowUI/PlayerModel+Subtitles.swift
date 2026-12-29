public import FlowPlayerAPI

// The subtitle track menus (docs/architecture/player-api.md#platform-integration).
extension PlayerModel {
    /// `sub.track`, `nil` for off: the menus' selection.
    public var subtitleTrack: Int? {
        get { player.value(of: .subTrack) }
        set { set(.subTrack, to: newValue) }
    }

    /// The subtitle entries of `playback.tracks`.
    public var subtitleTracks: [PlayerTrack] {
        player.value(of: .playbackTracks).filter { $0.kind == .subtitle }
    }

    /// Subtitles show over video only, so media without video offers none.
    public var offersSubtitles: Bool {
        player.value(of: .videoDisplaySize) != nil && !subtitleTracks.isEmpty
    }
}
