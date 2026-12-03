import FlowMedia
import FlowModuleAPI
import libavutil

/// Matroska seeks resend no subtitle block from before the landing cluster, though one may still show there
/// (docs/architecture/modules.md#ffmpeg). As in mpv's subtitle preroll, `FFmpegDemuxer` starts reading a keyframe
/// earlier, and this passes on what the direct seek would have returned, plus the earlier subtitle blocks still showing
/// at the landing keyframe. Arrays are sized once; the Demux thread only overwrites them.
struct SubtitlePreroll {
    /// How far before the landing keyframe subtitles are looked for, rounded down to an earlier keyframe; mpv's
    /// `demuxer-mkv-subtitle-preroll-secs`.
    static let window = MediaTime(seconds: 1)

    private let isSubtitle: [Bool]
    private let isMedia: [Bool]
    /// The landing keyframe in each stream's time base.
    private var landing: [Int64]
    /// File position of the cluster the direct seek reads from.
    private var landingPosition: Int64 = 0
    private(set) var isActive = false

    init(tracks: [Track]) {
        isSubtitle = tracks.map { if case .subtitle = $0.format { true } else { false } }
        isMedia = tracks.map {
            switch $0.format {
            case .video, .audio: true
            case .subtitle, .other: false
            }
        }
        landing = Array(repeating: 0, count: tracks.count)
    }

    /// Whether `enabled` has a subtitle track to preroll for, and audio or video that the preroll must not change.
    func applies(enabled: [Bool]) -> Bool {
        var subtitle = false
        var media = false
        for index in enabled.indices where enabled[index] {
            subtitle = subtitle || isSubtitle[index]
            media = media || isMedia[index]
        }
        return subtitle && media
    }

    /// After the read position moved back from the cluster at `position`, whose keyframe is at `time`.
    mutating func start(landingAt time: MediaTime, position: Int64, timeBases: [AVRational]) {
        for index in landing.indices {
            landing[index] = LibAV.timestamp(time, timeBases[index])
        }
        landingPosition = position
        isActive = true
    }

    mutating func stop() {
        isActive = false
    }

    /// Whether a packet read while active goes out; `time` and `duration` in its stream's time base, `position` in the
    /// file (−1 if unknown). Before the landing cluster only subtitle blocks still showing at the landing keyframe go
    /// out; from it on, libavformat's rule after a direct seek: audio and video from the first keyframe at or after the
    /// landing time, which ends the preroll.
    mutating func admits(stream index: Int, time: Int64?, duration: Int64, position: Int64, isKeyframe: Bool) -> Bool {
        let beforeLanding = position >= 0 && position < landingPosition
        if isSubtitle[index] {
            guard beforeLanding, let time, duration > 0 else { return true }
            return time + duration > landing[index]
        }
        guard isMedia[index] else { return true }
        guard !beforeLanding, let time, time >= landing[index], isKeyframe else { return false }
        isActive = false
        return true
    }
}
