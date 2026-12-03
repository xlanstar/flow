import libavcodec
import libavformat
import libavutil

/// Reads MPEG-TS raw times by file position for `ClockTimeline` (docs/architecture/modules.md#ffmpeg). libavformat's
/// timestamp search assumes one clock through the file and indexes the times it reads, so opening and seeking search
/// positions here instead. Control plane and Demux thread, never at once; borrows the demuxer's context and packet.
struct ClockReader {
    /// `time`: raw time of the first packet of the stream sampled starting at or after `position`.
    struct Sample {
        var position: Int64
        var time: Int64
    }

    /// Positions sampled evenly while opening, besides the head and the tail.
    static let sampleCount = 15
    /// Positions probed at most while opening, the samples included.
    static let probeLimit = 64
    /// Spans read in full rather than searched further, while opening and seeking.
    static let windowBytes: Int64 = 256 << 10
    /// Packets a probe reads at most for a time.
    static let probePackets = 256
    /// Time per byte off the median by more than this factor may hide a jump; within it, rate changes of encodes.
    static let rateFactor = 2.0

    let format: UnsafeMutablePointer<AVFormatContext>
    let packet: UnsafeMutablePointer<AVPacket>
    let io: MediaSourceIO
    let interrupt: FFmpegInterrupt
    let timeBases: [AVRational]
    /// Sampled while opening: the first video stream, else the first audio stream. One stream's times rise steadily,
    /// while streams interleave by up to the muxer's delay.
    let stream: Int
    /// File size; not positive when unknown.
    let size: Int64

    func seek(byte position: Int64) throws(FFmpegError) {
        let code = av_seek_frame(format, -1, position, AVSEEK_FLAG_BYTE)
        guard code >= 0 else { throw io.error("av_seek_frame", code) }
    }

    /// The sample of `stream` at `position`; `nil` if no packet of it starts from there to `limit`.
    func probe(at position: Int64, stream: Int, before limit: Int64 = .max) throws(FFmpegError) -> Sample? {
        try seek(byte: position)
        var sample: Sample?
        for _ in 0..<Self.probePackets {
            guard av_read_frame(format, packet) >= 0 else { break }
            defer { av_packet_unref(packet) }
            let raw = packet.pointee.dts != LibAV.noPTS ? packet.pointee.dts : packet.pointee.pts
            // A PES begun before the position may still come out.
            guard Int(packet.pointee.stream_index) == stream, raw != LibAV.noPTS, packet.pointee.pos >= position else { continue }
            if packet.pointee.pos < limit { sample = Sample(position: position, time: ClockTimeline.clock(raw, timeBases[stream])) }
            break
        }
        if interrupt.isSet { throw .cancelled }
        return sample
    }

    /// Places every packet from `start` until one starts at or after `stop` (the end if `nil`), and returns the last
    /// sample read.
    @discardableResult
    func read(from start: Sample, to stop: Int64?, into timeline: inout ClockTimeline) throws(FFmpegError) -> Sample {
        try seek(byte: start.position)
        timeline.restart(at: timeline.segments.count - 1, time: start.time)
        var end = start
        while av_read_frame(format, packet) >= 0 {
            defer { av_packet_unref(packet) }
            let index = Int(packet.pointee.stream_index)
            guard index < timeBases.count else { continue }
            _ = timeline.place(packet, stream: index, from: timeBases[index])
            let raw = packet.pointee.dts != LibAV.noPTS ? packet.pointee.dts : packet.pointee.pts
            if index == stream, raw != LibAV.noPTS, packet.pointee.pos >= 0 {
                end = Sample(position: packet.pointee.pos, time: ClockTimeline.clock(raw, timeBases[index]))
            }
            if let stop, packet.pointee.pos >= stop { break }
        }
        if interrupt.isSet { throw .cancelled }
        return end
    }

    /// Cuts the file into segments: reads the head, samples `sampleCount` positions and the start of the last
    /// `tailBytes`, searches sample intervals that may hide a jump down to `windowBytes` and reads those, then reads the
    /// tail, whose last packets end the last segment.
    func scan(into timeline: inout ClockTimeline, tailBytes: Int64) throws(FFmpegError) {
        let head = try read(from: Sample(position: 0, time: timeline.origin), to: Self.windowBytes, into: &timeline)
        guard !timeline.segments.isEmpty else { return }
        let tail = max(size - tailBytes, 0)
        var samples = [head]
        for index in 1...Self.sampleCount {
            let position = size * Int64(index) / Int64(Self.sampleCount + 1)
            guard position > head.position + Self.windowBytes, position < tail else { continue }
            if let sample = try probe(at: position, stream: stream) { samples.append(sample) }
        }
        if tail > head.position, let sample = try probe(at: tail, stream: stream) { samples.append(sample) }
        var search = Search(rate: Self.medianRate(samples), budget: Self.probeLimit - samples.count)
        for (from, to) in zip(samples, samples.dropFirst()) {
            try resolve(from, to, &search, into: &timeline)
        }
        try read(from: samples[samples.count - 1], to: nil, into: &timeline)
        timeline.finishScan()
    }

    /// Moves the read position into the segment of media time `time`, at most `windowBytes` before where `stream`'s raw
    /// time `time` would be read, and restarts `timeline` there; reads go on from libavformat's next packet.
    func seek(to time: Int64, stream: Int, timeline: inout ClockTimeline) throws(FFmpegError) {
        guard !timeline.segments.isEmpty else {
            try seek(byte: 0)
            return
        }
        let index = timeline.locate(time)
        let segment = timeline.segments[index]
        let target = time - segment.offset
        let limit = index + 1 < timeline.segments.count ? timeline.segments[index + 1].position : size
        var low = Sample(position: segment.position, time: segment.start)
        var high = Sample(position: max(limit, low.position), time: segment.end)
        // As libavformat's search: interpolate, and bisect after a step that halved nothing.
        var interpolates = true
        while high.position - low.position > Self.windowBytes {
            let width = high.position - low.position
            var guess = low.position + width / 2
            if interpolates, high.time > low.time, target > low.time {
                guess = low.position + av_rescale(target - low.time, width, high.time - low.time)
            }
            let position = min(max(guess, low.position + Self.windowBytes / 2), high.position - Self.windowBytes / 2)
            if let sample = try probe(at: position, stream: stream, before: limit), timeline.contains(index, sample.time) {
                if sample.time <= target { low = sample } else { high = sample }
            } else {
                high.position = position
            }
            interpolates = high.position - low.position <= width / 2
        }
        try seek(byte: low.position)
        timeline.restart(at: index, time: low.time)
    }

    private struct Search {
        /// Median time per byte between samples; `nil` when no interval runs forward.
        let rate: Double?
        var budget: Int
        /// An interval was left unresolved: what follows may be on another clock, so the rest stays unknown until the
        /// tail rather than extending the last segment.
        var gaveUp = false
    }

    /// Finds the segments between `from`, in the last segment, and `to`.
    private func resolve(_ from: Sample, _ to: Sample, _ search: inout Search, into timeline: inout ClockTimeline) throws(FFmpegError) {
        guard !search.gaveUp else { return }
        if to.position - from.position <= Self.windowBytes {
            try read(from: from, to: to.position, into: &timeline)
            return
        }
        if Self.isSteady(from, to, rate: search.rate) {
            timeline.extend(to: to.time)
            return
        }
        guard search.budget > 0,
              let middle = try probe(at: from.position + (to.position - from.position) / 2, stream: stream)
        else {
            search.gaveUp = true
            return
        }
        search.budget -= 1
        try resolve(from, middle, &search, into: &timeline)
        try resolve(middle, to, &search, into: &timeline)
    }

    private static func isSteady(_ from: Sample, _ to: Sample, rate: Double?) -> Bool {
        guard let rate, to.time >= from.time, to.position > from.position else { return false }
        let observed = Double(to.time - from.time) / Double(to.position - from.position)
        return observed <= rate * rateFactor && observed >= rate / rateFactor
    }

    private static func medianRate(_ samples: [Sample]) -> Double? {
        let rates = zip(samples, samples.dropFirst()).compactMap { from, to in
            to.time > from.time && to.position > from.position ? Double(to.time - from.time) / Double(to.position - from.position) : nil
        }.sorted()
        return rates.isEmpty ? nil : rates[rates.count / 2]
    }
}
