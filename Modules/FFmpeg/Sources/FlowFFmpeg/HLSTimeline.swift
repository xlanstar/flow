import FlowMedia
import libavcodec
import libavformat
import libavutil

/// HLS media time (docs/architecture/modules.md#ffmpeg): counted from the first packet, so a live stream starts at 0 too.
struct HLSTimeline {
    /// The first packet's decode time (`AV_TIME_BASE`); `nil` before it.
    private(set) var origin: Int64?
    /// The first packet's presentation time (`AV_TIME_BASE`), which lies in the segment playback started with.
    private var firstPTS: Int64 = 0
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
            firstPTS = packet.pointee.pts != LibAV.noPTS ? av_rescale_q(packet.pointee.pts, timeBases[index], LibAV.microseconds) : origin
            ticks = timeBases.map { av_rescale_q(origin, LibAV.microseconds, $0) }
        }
        guard index < ticks.count else { return }
        if packet.pointee.pts != LibAV.noPTS { packet.pointee.pts -= ticks[index] }
        if packet.pointee.dts != LibAV.noPTS { packet.pointee.dts -= ticks[index] }
    }

    /// The hls demuxer's timestamp for media time `time` in stream `index` of `format`: before the end of the playlist,
    /// past which its seek fails, and not before the first packet, where it would land in the segment before. The
    /// demuxer counts segments from the earliest time in the first one, `start_time`, not from `origin`.
    func timestamp(_ time: MediaTime, stream index: Int, in format: UnsafeMutablePointer<AVFormatContext>) -> Int64 {
        guard let stream = format.pointee.streams[index]?.pointee else { return LibAV.noPTS }
        let base = stream.time_base
        // Without a timed packet, there is no `origin`.
        guard index < ticks.count else { return LibAV.timestamp(time, base) }
        // 1 µs later, as the demuxer rounds down to one.
        let first = av_rescale_q_rnd(firstPTS + 1, LibAV.microseconds, base, AV_ROUND_UP)
        let timestamp = max(LibAV.timestamp(time, base) + ticks[index], first)
        guard format.pointee.duration != LibAV.noPTS else { return timestamp }
        let start = stream.start_time != LibAV.noPTS ? stream.start_time : ticks[index]
        return min(timestamp, start + av_rescale_q(format.pointee.duration, LibAV.microseconds, base) - 1)
    }
}
