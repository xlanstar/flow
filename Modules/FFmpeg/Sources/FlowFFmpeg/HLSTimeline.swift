import FlowMedia
import libavcodec
import libavformat
import libavutil

/// HLS media time (docs/architecture/modules.md#ffmpeg): counted from the first packet, as the hls demuxer counts its
/// seeks (`first_timestamp`), so a live stream starts at 0 too.
struct HLSTimeline {
    /// The first packet's time (`AV_TIME_BASE`); `nil` before it.
    private(set) var origin: Int64?
    /// `origin` per stream, in its time base.
    private var ticks: [Int64] = []

    /// A stream the container announced; `addStream` before `place` for its packets.
    mutating func addStream(timeBase: AVRational) {
        if let origin { ticks.append(av_rescale_q(origin, LibAV.microseconds, timeBase)) }
    }

    /// Counts `packet`'s times from `origin`, which the first packet with a time sets. `timeBases` per stream.
    mutating func place(_ packet: UnsafeMutablePointer<AVPacket>, stream index: Int, timeBases: [AVRational]) {
        if origin == nil {
            let first = packet.pointee.dts != LibAV.noPTS ? packet.pointee.dts : packet.pointee.pts
            guard first != LibAV.noPTS, index < timeBases.count else { return }
            let origin = av_rescale_q(first, timeBases[index], LibAV.microseconds)
            self.origin = origin
            ticks = timeBases.map { av_rescale_q(origin, LibAV.microseconds, $0) }
        }
        guard index < ticks.count else { return }
        if packet.pointee.pts != LibAV.noPTS { packet.pointee.pts -= ticks[index] }
        if packet.pointee.dts != LibAV.noPTS { packet.pointee.dts -= ticks[index] }
    }

    /// The hls demuxer's timestamp for media time `time` in a stream of time base `base`: before the end of the playlist
    /// (`duration`, `AV_TIME_BASE`), past which its seek fails.
    func timestamp(_ time: MediaTime, stream index: Int, base: AVRational, duration: Int64) -> Int64 {
        let timestamp = LibAV.timestamp(time, base)
        guard index < ticks.count else { return timestamp }
        guard duration != LibAV.noPTS else { return timestamp + ticks[index] }
        return min(timestamp, av_rescale_q(duration, LibAV.microseconds, base) - 1) + ticks[index]
    }
}
