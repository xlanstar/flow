import FlowMedia
import FlowPlayerAPI
import Foundation

/// What Now Playing shows of the loaded media (docs/architecture/player-api.md#platform-integration).
struct NowPlayingInfo: Equatable {
    enum State {
        case playing
        case paused
    }

    var title: String
    var duration: Double?
    /// Seconds at the moment of the update; the system advances it by `rate`.
    var elapsed: Double
    /// 0 unless playing, so the system holds `elapsed`.
    var rate: Double
    var state: State
    /// No video track: shown as audio.
    var isAudio: Bool
    /// `playback.seekable`: the skip and position commands need it.
    var isSeekable: Bool
}

@MainActor
extension NowPlayingInfo {
    /// `nil` without media.
    init?(_ player: any PlayerAPI) {
        guard let path = player.value(of: .playbackPath) else { return nil }
        let playing = player.value(of: .playbackState) == .playing
        title = PlayerModel.title(of: path)
        duration = player.value(of: .playbackDuration)?.seconds
        elapsed = player.value(of: .playbackPosition).seconds
        rate = playing ? player.value(of: .playbackRate) : 0
        state = playing ? .playing : .paused
        let tracks = player.value(of: .playbackTracks)
        isAudio = !tracks.isEmpty && !tracks.contains { $0.kind == .video }
        isSeekable = player.value(of: .playbackSeekable)
    }
}

/// A media key or remote command (Control Center, AirPods, Touch Bar).
enum RemoteCommand: Equatable {
    case play
    case pause
    case togglePlayPause
    /// Seconds from the position; negative skips back.
    case skip(Double)
    /// To seconds from the start.
    case seek(Double)
}
