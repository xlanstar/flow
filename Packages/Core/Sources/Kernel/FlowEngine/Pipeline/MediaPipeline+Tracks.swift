import FlowMedia
import FlowPlayerAPI

extension MediaPipeline {
    /// `playback.tracks`: the video, audio, and subtitle tracks, numbered per kind in container order like `sub.track`.
    var trackList: [PlayerTrack] {
        // Counters rather than a dictionary: each specialization costs binary size.
        var videos = 0, audios = 0, subtitleCount = 0
        return tracks.compactMap { track in
            var entry: PlayerTrack
            switch track.format {
            case .video(let format):
                videos += 1
                entry = PlayerTrack(kind: .video, number: videos, codec: format.codec)
            case .audio(let format):
                audios += 1
                entry = PlayerTrack(kind: .audio, number: audios, codec: format.codec)
            case .subtitle(let format):
                subtitleCount += 1
                entry = PlayerTrack(kind: .subtitle, number: subtitleCount, codec: format.codec)
            case .other:
                return nil
            }
            entry.language = track.language
            entry.title = track.title
            entry.isDefault = track.isDefault
            entry.isSelected = entry.kind == .subtitle ? entry.number == subtitles.number : playingTracks.contains(track.index)
            return entry
        }
    }
}
