import FlowMedia
import libavcodec
import libavutil

/// MPEG-TS media time across clock discontinuities (docs/architecture/modules.md#ffmpeg). Splices and clock resets
/// restart the raw clock, so the file is cut into segments, each with one offset that continues after the previous
/// segment's end; the streams of a segment share it and keep their sync. Times are in `base` units; the Demux thread
/// places every packet, allocating only when it finds a segment.
struct ClockTimeline {
    /// MPEG-TS's 90 kHz clock; libavformat gives every MPEG-TS stream this time base.
    static let base = AVRational(num: 1, den: 90_000)
    /// A stream's raw time moving further than this from its last one, or from a segment's range, is a jump: a few
    /// frames beyond libavformat's interleaving of streams.
    static let tolerance: Int64 = 90_000
    /// How far a segment's packets may start before the one that opened it: streams interleave by PES.
    static let positionSlack: Int64 = 1 << 20
    /// PTS and DTS are 33-bit.
    static let wrap: Int64 = 1 << 33

    struct Segment {
        /// File position of the packet that opened it; seeks search from here.
        var position: Int64
        /// Raw time (DTS, else PTS) of that packet.
        var start: Int64
        /// Latest raw end (PTS plus duration) of its audio and video.
        var end: Int64
        /// Added to raw times.
        var offset: Int64

        var mediaStart: Int64 { start + offset }
        var mediaEnd: Int64 { end + offset }
    }

    private struct Stream {
        /// Audio or video: other streams (subtitles) are sparse and only follow.
        let isMedia: Bool
        var segment = 0
        /// Raw time of its last packet; `nil` since a restart.
        var last: Int64?
        /// Latest raw end in `segment` since a restart.
        var end = Int64.min
    }

    /// Media time 0, as raw time.
    let origin: Int64
    /// In file order.
    private(set) var segments: [Segment] = []
    private var streams: [Stream]
    /// The newest segment a stream is in, and the raw time last placed: where streams without history start.
    private(set) var current = 0
    private(set) var latest: Int64 = 0
    private var position: Int64 = 0
    /// Segment ends were read to the end of the file (`ClockReader.scan`): a segment found inside one later takes the
    /// rest of its end.
    private var isScanned = false

    init(origin: Int64, isMedia: [Bool]) {
        self.origin = origin
        streams = isMedia.map { Stream(isMedia: $0) }
        segments.reserveCapacity(16)
    }

    /// Media time where the last segment ends; `nil` before any packet.
    var end: Int64? { segments.last?.mediaEnd }

    /// `value` in time base `from`, converted to `base`.
    @inline(__always)
    static func clock(_ value: Int64, _ from: AVRational) -> Int64 {
        from.num == base.num && from.den == base.den ? value : av_rescale_q(value, from, base)
    }

    /// Places `packet` of stream `index` (time base `from`) and returns its media times.
    mutating func place(_ packet: UnsafePointer<AVPacket>, stream index: Int, from: AVRational) -> (pts: MediaTime?, dts: MediaTime?) {
        let rawDTS = packet.pointee.dts
        let rawPTS = packet.pointee.pts
        guard rawDTS != LibAV.noPTS || rawPTS != LibAV.noPTS else { return (nil, nil) }
        let dts = rawDTS == LibAV.noPTS ? nil : Self.clock(rawDTS, from)
        var pts = rawPTS == LibAV.noPTS ? nil : Self.clock(rawPTS, from)
        // Each field wraps on its own; one packet's PTS and DTS are close.
        if let dts, let raw = pts {
            if raw - dts > Self.wrap / 2 { pts = raw - Self.wrap } else if dts - raw > Self.wrap / 2 { pts = raw + Self.wrap }
        }
        let time = dts ?? pts ?? 0
        let duration = packet.pointee.duration > 0 ? Self.clock(packet.pointee.duration, from) : 0
        let offset = place(stream: index, time: time, end: (pts ?? time) + duration, position: packet.pointee.pos)
        return (pts.flatMap { LibAV.time($0 + offset, Self.base) }, dts.flatMap { LibAV.time($0 + offset, Self.base) })
    }

    /// Places a packet whose raw time is `time` (DTS, else PTS) and returns its segment's offset.
    mutating func place(stream index: Int, time: Int64, end: Int64, position: Int64) -> Int64 {
        if position >= 0 { self.position = position }
        guard index < streams.count, streams[index].isMedia else { return follow(time) }
        guard !segments.isEmpty else {
            segments.append(Segment(position: max(position, 0), start: time, end: end, offset: -origin))
            streams[index].last = time
            streams[index].end = end
            latest = time
            return -origin
        }
        let stream = streams[index]
        let segment = if let last = stream.last, abs(time - last) <= Self.tolerance {
            stream.segment
        } else {
            resolve(stream, time: time)
        }
        let continues = stream.last != nil && stream.segment == segment
        streams[index] = Stream(isMedia: true, segment: segment, last: time, end: continues ? max(stream.end, end) : end)
        if segment >= current {
            current = segment
            latest = time
        }
        if segment == segments.count - 1 { segments[segment].end = max(segments[segment].end, end) }
        return segments[segment].offset
    }

    /// After a seek to `segment`, landing near raw `time`: streams start again without history.
    mutating func restart(at segment: Int, time: Int64) {
        for index in streams.indices {
            streams[index].last = nil
            streams[index].end = .min
        }
        current = max(min(segment, segments.count - 1), 0)
        latest = time
    }

    mutating func finishScan() {
        isScanned = true
    }

    /// Raw `time` was read in the last segment (a sample while scanning).
    mutating func extend(to time: Int64) {
        guard !segments.isEmpty else { return }
        segments[segments.count - 1].end = max(segments[segments.count - 1].end, time)
    }

    /// The segment that media time `time` falls in.
    func locate(_ time: Int64) -> Int {
        segments.lastIndex { $0.mediaStart <= time } ?? 0
    }

    /// Whether raw `time` falls in `segment`, give or take `tolerance`.
    func contains(_ segment: Int, _ time: Int64) -> Bool {
        time >= segments[segment].start - Self.tolerance && time <= segments[segment].end + Self.tolerance
    }

    /// A media packet that jumped from its stream's last time, or the first since a restart.
    private mutating func resolve(_ stream: Stream, time: Int64) -> Int {
        let segment = stream.last == nil ? current : stream.segment
        let reference = stream.last ?? latest
        if stream.last == nil {
            if contains(segment, time) { return segment }
            // Read past the position a seek landed on: the previous segment's last packets.
            if segment > 0, contains(segment - 1, time) { return segment - 1 }
        }
        let next = segment + 1
        if next < segments.count, contains(next, time), position >= segments[next].position - Self.positionSlack { return next }
        // A gap, as when a stream misses packets: the other streams went on to `time`.
        if time > reference, contains(segment, time), segment < current || time <= latest + Self.tolerance { return segment }
        return split(after: segment, time: time, reference: reference)
    }

    /// Opens a segment at `time` after `segment`, continuing after the latest end there; the 33-bit wrap continues
    /// exactly.
    private mutating func split(after segment: Int, time: Int64, reference: Int64) -> Int {
        var before = Int64.min
        for stream in streams where stream.isMedia && stream.last != nil && stream.segment == segment {
            before = max(before, stream.end)
        }
        if before == .min { before = segments[segment].end }
        let offset = abs(time + Self.wrap - reference) <= Self.tolerance
            ? segments[segment].offset + Self.wrap
            : before + segments[segment].offset - time
        let opened = Segment(position: position, start: time, end: isScanned ? max(time, segments[segment].end) : time, offset: offset)
        segments[segment].end = before
        segments.insert(opened, at: segment + 1)
        for index in streams.indices where streams[index].segment > segment {
            streams[index].segment += 1
        }
        if current > segment { current += 1 }
        // Later segments continue after this one.
        for index in (segment + 2)..<segments.count {
            segments[index].offset = segments[index - 1].mediaEnd - segments[index].start
        }
        return segment + 1
    }

    /// Subtitles and other sparse streams: the newest segment, or the one before for stragglers.
    private func follow(_ time: Int64) -> Int64 {
        guard !segments.isEmpty else { return -origin }
        if current > 0, !contains(current, time), contains(current - 1, time) { return segments[current - 1].offset }
        return segments[current].offset
    }
}
