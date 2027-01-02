import FlowMedia
import FlowModuleAPI
import Foundation
import libavcodec
import libavformat
import libavutil

/// libavformat demuxer reading through a `MediaSource` (docs/architecture/modules.md#ffmpeg).
struct FFmpegDemuxerFactory: DemuxerFactory {
    var id: String { "ffmpeg" }

    /// Reads the head of the source and asks libavformat's probes.
    func probe(_ source: any MediaSource) -> ProbeScore {
        LibAV.installLog
        let size = 4096
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: size + Int(AVPROBE_PADDING_SIZE), alignment: 16)
        defer { buffer.deallocate() }
        buffer.initializeMemory(as: UInt8.self, repeating: 0)
        var filled = 0
        while filled < size {
            guard let count = try? source.read(into: UnsafeMutableRawBufferPointer(rebasing: buffer[filled..<size]), at: Int64(filled)),
                  count > 0 else { break }
            filled += count
        }
        guard filled > 0 else { return .unsupported }
        var score: Int32 = 0
        let format = source.url.lastPathComponent.withCString { name in
            var data = AVProbeData()
            data.filename = name
            data.buf = buffer.baseAddress?.assumingMemoryBound(to: UInt8.self)
            data.buf_size = Int32(filled)
            return av_probe_input_format3(&data, 1, &score)
        }
        // Like libavformat on a partial buffer, scores up to AVPROBE_SCORE_RETRY (25) are misdetections: MP3 frame sync
        // matches noise with 1.
        guard format != nil, score > 25 else { return .unsupported }
        // AVPROBE_SCORE_EXTENSION (50) and AVPROBE_SCORE_MAX (100) line up with `.fileExtension` and `.certain`.
        return ProbeScore(rawValue: Int(min(score, 100)))
    }

    func make(_ source: any MediaSource, opener: any MediaOpener) throws -> any Demuxer {
        LibAV.installLog
        return try FFmpegDemuxer(source: source, opener: opener)
    }
}

/// After `init`, every method runs on the Demux thread but `cancel()`.
final class FFmpegDemuxer: Demuxer {
    /// Fixed once `init` returns.
    private(set) var tracks: [Track] = []
    private(set) var attachments: [Attachment] = []
    private let interrupt = FFmpegInterrupt()
    private let io: MediaSourceIO
    /// URLs the container names: HLS variant playlists and segments.
    private let openerIO: MediaOpenerIO
    private let format: UnsafeMutablePointer<AVFormatContext>
    /// Fixed once `init` returns.
    let isSeekable: Bool
    /// HLS (docs/architecture/modules.md#ffmpeg): media time is `hlsTimeline`'s, and seeks go by time only.
    private let isHLS: Bool
    @exclusivity(unchecked) private var hlsTimeline = HLSTimeline()
    // Unchecked below: only the Demux thread touches them after `init`, and a dynamic check would cost every packet.
    /// Per stream, like the next two; streams the container announces after `init` are not read.
    @exclusivity(unchecked) private var timeBases: [AVRational] = []
    @exclusivity(unchecked) private var enabled: [Bool] = []
    /// H.264 / HEVC in Annex B form, which `converter` rewrites for the track's record.
    @exclusivity(unchecked) private var annexB: [Bool] = []
    @exclusivity(unchecked) private var converter: AnnexBConverter?
    /// Until `init` returns, streams announced with their first packet (FLV, MPEG-TS) join.
    private var opening = true
    /// MPEG-TS, Ogg, and live FLV (`AVFMT_TS_DISCONT`): timestamps that may jump, and seeks that land on any packet.
    private let hasClockTimestamps: Bool
    /// MPEG-TS: its clock starts anywhere (a broadcast's), and there is no index. Set up after the tracks; packets read
    /// before have raw times.
    @exclusivity(unchecked) private var timeline: ClockTimeline?
    /// Searches MPEG-TS by file position for `timeline`.
    private var clock: ClockReader?
    /// Raw ADTS AAC: times every packet, which libavformat leaves untimed, and indexes frames for seeks.
    @exclusivity(unchecked) private var adts: ADTSTimeline?
    /// MPEG-TS, per stream: AAC's (ADTS or LATM) times the frames of a PES after the first.
    @exclusivity(unchecked) private var continuations: [AACContinuation?] = []
    /// Reused for every read; its data buffer moves to the `Packet` owner.
    private let packet: UnsafeMutablePointer<AVPacket>
    /// Packets `readAhead` read before `readPacket` asked for them, returned first in order from `aheadStart`; a seek
    /// drops them. For codec parameters only packets carry (VP9's `vpcC`).
    @exclusivity(unchecked) private(set) var ahead: [Packet] = []
    @exclusivity(unchecked) private var aheadStart = 0
    /// Matroska: seeks read from a keyframe earlier for the subtitle blocks covering the landing keyframe.
    private let prerollsSubtitles: Bool
    @exclusivity(unchecked) private var preroll: SubtitlePreroll

    /// Packets read at most while opening for what tracks lack (`completeTracks`), those of other tracks included.
    static let readAheadLimit = 256
    /// Packets read at most after a seek for a keyframe (`startAtKeyframe`); a GOP of several seconds with audio.
    static let keyframeSearchLimit = 1024
    /// Bytes from the end read for MPEG-TS's duration; several frames at the bitrate of UHD Blu-ray.
    static let tailBytes: Int64 = 4 << 20

    /// Control plane. Opens the container and reads its header; packets are read ahead only for what the header lacks
    /// (`completeTracks`). `opener` opens the URLs the container names.
    init(source: any MediaSource, opener: any MediaOpener) throws(FFmpegError) {
        io = try MediaSourceIO(source: source, interrupt: interrupt)
        openerIO = MediaOpenerIO(opener: opener, interrupt: interrupt, opensFiles: source.url.isFileURL)
        guard var format = avformat_alloc_context() else { throw .outOfMemory }
        format.pointee.pb = io.context
        format.pointee.flags |= AVFMT_FLAG_CUSTOM_IO
        // Loops inside libavformat poll it besides `MediaSourceIO`; `interrupt` outlives the context, as `openerIO` does.
        format.pointee.interrupt_callback = interrupt.callback
        openerIO.install(on: format)
        var opened: UnsafeMutablePointer<AVFormatContext>? = format
        // The hls demuxer keeps a segment's connection for the next only through FFmpeg's http protocol, not built:
        // each segment, or run of byte ranges that follow each other, is opened and closed through `openerIO`.
        // Explicit, as hls warns when it turns them off itself.
        var options: OpaquePointer?
        av_dict_set(&options, "http_persistent", "0", 0)
        av_dict_set(&options, "http_multiple", "0", 0)
        let code = Self.formatURL(source.url).withCString { avformat_open_input(&opened, $0, nil, &options) }
        // Other formats leave the hls options.
        av_dict_free(&options)
        // On failure avformat_open_input frees the context; the custom AVIOContext stays ours.
        guard code >= 0, let opened else { throw io.error("avformat_open_input", code, otherSource: openerIO.failure) }
        // Allocated last of what deinit frees: a throw before every property is set skips deinit.
        guard let packet = av_packet_alloc() else {
            var context: UnsafeMutablePointer<AVFormatContext>? = opened
            avformat_close_input(&context)
            throw .outOfMemory
        }
        self.packet = packet
        format = opened
        self.format = format

        prerollsSubtitles = format.pointee.iformat.map { String(cString: $0.pointee.name).hasPrefix("matroska") } ?? false
        hasClockTimestamps = format.pointee.iformat.map { $0.pointee.flags & AVFMT_TS_DISCONT != 0 } ?? false
        let formatName = format.pointee.iformat.map { String(cString: $0.pointee.name) }
        let isTransportStream = formatName == "mpegts"
        isHLS = formatName == "hls"
        // The playlist's own source is not read by offset again. Only a live playlist has no duration; the hls demuxer
        // seeks in the segments it lists, but they expire (docs/architecture/modules.md#ffmpeg).
        isSeekable = isHLS ? format.pointee.duration != LibAV.noPTS : source.isSeekable
        if formatName == "aac" {
            // libavformat's `data_offset`, where the first frame starts: `avio_tell`, an inline function in C.
            let start = format.pointee.pb.map { $0.pointee.pos - Int64($0.pointee.buf_end - $0.pointee.buf_ptr) } ?? 0
            adts = ADTSTimeline(start: start)
        }
        preroll = SubtitlePreroll(tracks: [])
        addStreams()
        let variant = isHLS ? HLSVariants.choose(in: format) : nil
        try completeTracks(probesPrivateStreams: isTransportStream)
        try findSoftTelecine(readsAhead: isTransportStream)
        if isTransportStream { try openTimeline() }
        // HLS segments are mostly MPEG-TS, whose PES carry several AAC frames.
        if isTransportStream || isHLS {
            continuations = (0..<enabled.count).map { index in
                guard index < tracks.count, case .audio(let audio) = tracks[index].format else { return nil }
                switch audio.codec.avCodecID {
                case AV_CODEC_ID_AAC: return AACContinuation(.adts)
                case AV_CODEC_ID_AAC_LATM: return AACContinuation(.latm)
                default: return nil
                }
            }
        }
        if adts != nil { try estimateADTSDuration() }
        if isHLS {
            // Before any seek, which counts from it.
            if hlsTimeline.origin == nil { _ = try readAhead(limit: 1) { _ in true } }
            tracks = HLSVariants.tracks(tracks, variant: variant)
        }
        opening = false
        attachments = (0..<enabled.count).compactMap { format.pointee.streams[$0].flatMap(TrackMapping.attachment) }
        preroll = SubtitlePreroll(tracks: tracks)
    }

    deinit {
        var format: UnsafeMutablePointer<AVFormatContext>? = format
        avformat_close_input(&format)
        var packet: UnsafeMutablePointer<AVPacket>? = packet
        av_packet_free(&packet)
    }

    func setEnabledTracks(_ indices: Set<Int>) {
        for index in enabled.indices {
            enabled[index] = indices.contains(index)
            // libavformat skips discarded streams without reading their samples.
            format.pointee.streams[index]?.pointee.discard = enabled[index] ? AVDISCARD_DEFAULT : AVDISCARD_ALL
        }
    }

    func readPacket() throws -> Packet? {
        if interrupt.isSet { throw FFmpegError.cancelled }
        if aheadStart < ahead.count, let packet = takeAhead() { return packet }
        return try readFromFormat()
    }

    /// Any thread: `MediaSourceIO` and libavformat stop at their next check, and later calls throw `.cancelled`; so do
    /// the opens and reads of the URLs the container names.
    func cancel() {
        interrupt.set()
        openerIO.cancel()
    }

    /// Reads up to `limit` packets ahead of `readPacket` until one satisfies `found`, and returns it; `nil` at the end of
    /// the stream or the limit. `readPacket` returns every packet read, in order, before reading on.
    func readAhead(limit: Int, until found: (Packet) -> Bool) throws(FFmpegError) -> Packet? {
        if interrupt.isSet { throw FFmpegError.cancelled }
        for _ in 0..<limit {
            guard let packet = try readFromFormat() else { return nil }
            ahead.append(packet)
            if found(packet) { return packet }
        }
        return nil
    }

    /// The next packet read ahead of a track still enabled.
    private func takeAhead() -> Packet? {
        while aheadStart < ahead.count {
            let packet = ahead[aheadStart]
            aheadStart += 1
            if aheadStart == ahead.count {
                ahead.removeAll(keepingCapacity: true)
                aheadStart = 0
            }
            if enabled[packet.trackIndex] { return packet }
        }
        return nil
    }

    private func readFromFormat() throws(FFmpegError) -> Packet? {
        while true {
            let code = av_read_frame(format, packet)
            // A read cut short by `cancel()` sets the AVIOContext's `eof_reached`; demuxers that check it report the end.
            if code == LibAV.eof {
                if interrupt.isSet { throw FFmpegError.cancelled }
                return nil
            }
            if code == LibAV.again { continue }
            guard code >= 0 else { throw error("av_read_frame", code) }
            defer { av_packet_unref(packet) }

            let index = Int(packet.pointee.stream_index)
            if opening, index >= enabled.count { addStreams() }
            if isHLS { hlsTimeline.place(packet, stream: index, timeBases: timeBases) }
            guard enabled.indices.contains(index), enabled[index], packet.pointee.size > 0,
                  !preroll.isActive || prerollAdmits(packet, stream: index) else { continue }
            // A no-op for av_read_frame's packets, which are refcounted.
            let refcounted = av_packet_make_refcounted(packet)
            guard refcounted >= 0 else { throw FFmpegError.call("av_packet_make_refcounted", refcounted) }
            if let made = try take(packet, stream: index) { return made }
        }
    }

    /// The contract's packet, which takes over `packet`'s buffer reference (zero-copy: `bytes` point into it).
    private func take(_ packet: UnsafeMutablePointer<AVPacket>, stream index: Int) throws(FFmpegError) -> Packet? {
        var padding = Int32(AV_INPUT_BUFFER_PADDING_SIZE)
        if annexB[index], let converter { padding = try converter.convert(packet) }
        guard let data = packet.pointee.data, let buffer = packet.pointee.buf else { return nil }
        packet.pointee.buf = nil
        let base = timeBases[index]
        let bytes = UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size))
        var times = timeline?.place(packet, stream: index, from: base)
            ?? (pts: LibAV.time(packet.pointee.pts, base), dts: LibAV.time(packet.pointee.dts, base))
        var duration = packet.pointee.duration > 0 ? LibAV.time(packet.pointee.duration, base) : nil
        if let frame = adts?.place(bytes, at: packet.pointee.pos) {
            times = (frame.pts, frame.pts)
            duration = frame.duration
        } else if index < continuations.count, let frame = continuations[index]?.place(bytes, pts: times.pts) {
            if times.pts == nil { times = (frame.pts, frame.pts) }
            duration = duration ?? frame.duration
        }
        return Packet(
            trackIndex: index,
            pts: times.pts,
            dts: times.dts,
            duration: duration,
            isKeyframe: packet.pointee.flags & AV_PKT_FLAG_KEY != 0,
            isDiscardable: packet.pointee.flags & AV_PKT_FLAG_DISCARD != 0,
            bytes: bytes,
            owner: FFmpegBuffer(buffer),
            trim: Self.trim(of: packet),
            padding: padding
        )
    }

    private func prerollAdmits(_ packet: UnsafeMutablePointer<AVPacket>, stream index: Int) -> Bool {
        let time = packet.pointee.pts != LibAV.noPTS ? packet.pointee.pts : packet.pointee.dts
        return preroll.admits(
            stream: index,
            time: time != LibAV.noPTS ? time : nil,
            duration: packet.pointee.duration,
            position: packet.pointee.pos,
            isKeyframe: packet.pointee.flags & AV_PKT_FLAG_KEY != 0
        )
    }

    /// `AV_PKT_DATA_SKIP_SAMPLES`: u32le dropped from the start, u32le from the end, then reasons.
    private static func trim(of packet: UnsafeMutablePointer<AVPacket>) -> SampleTrim {
        var size = 0
        guard let data = av_packet_get_side_data(packet, AV_PKT_DATA_SKIP_SAMPLES, &size), size >= 8 else { return .none }
        let raw = UnsafeRawPointer(data)
        let start = UInt32(littleEndian: raw.loadUnaligned(as: UInt32.self))
        let end = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
        return SampleTrim(start: Int32(clamping: start), end: Int32(clamping: end))
    }

    /// Seeks the first enabled video track (else the first enabled track) to the keyframe at or before `time`;
    /// libavformat aligns the other tracks to the time it lands on.
    func seek(to time: MediaTime, mode: SeekMode) throws {
        guard !timeBases.isEmpty else { return }
        if interrupt.isSet { throw FFmpegError.cancelled }
        ahead.removeAll(keepingCapacity: true)
        aheadStart = 0
        preroll.stop()
        for stream in continuations.indices { continuations[stream]?.reset() }
        let index = seekStream()
        if timeline != nil {
            try seekClock(to: time, stream: index)
        } else if adts != nil {
            try seekADTS(to: time)
        } else {
            var code = seekFormat(stream: index, to: time, flags: AVSEEK_FLAG_BACKWARD)
            if code < 0 {
                // Target before the first keyframe: land on the first one.
                code = seekFormat(stream: index, to: time, flags: 0)
            }
            guard code >= 0 else { throw error("av_seek_frame", code) }
            if prerollsSubtitles, preroll.applies(enabled: enabled) {
                try seekBackForSubtitles(stream: index, target: LibAV.timestamp(time, timeBases[index]))
            }
        }
        if hasClockTimestamps { try startAtKeyframe(stream: index, before: time) }
    }

    /// Without an index (MPEG-TS), the search by time lands on any packet, not always before `time`: reads ahead past
    /// the stream's last keyframe at or before `time`, seeking further back while there is none, and drops the packets
    /// before it.
    private func startAtKeyframe(stream index: Int, before time: MediaTime) throws(FFmpegError) {
        func isKeyframe(_ packet: Packet) -> Bool { packet.trackIndex == index && packet.isKeyframe }
        func isAfter(_ packet: Packet) -> Bool { (packet.pts ?? packet.dts).map { $0 > time } ?? false }
        let zero = MediaTime(value: 0, timescale: 1)
        var target = time
        var step: Int64 = 1
        while true {
            _ = try readAhead(limit: Self.keyframeSearchLimit) { isKeyframe($0) && isAfter($0) }
            // From the start, a target before the first keyframe lands on it.
            if let at = ahead.lastIndex(where: { isKeyframe($0) && !isAfter($0) }) ?? (target <= zero ? ahead.firstIndex(where: isKeyframe) : nil) {
                ahead.removeFirst(at)
                return
            }
            ahead.removeAll(keepingCapacity: true)
            if target <= zero { return }
            target = max(time - MediaTime(value: step, timescale: 1), zero)
            step *= 2
            if timeline != nil {
                try seekClock(to: target, stream: index)
                continue
            }
            // The search can land past the first packets; the start is a byte position, but in HLS, which seeks by time only.
            let code = target <= zero && !isHLS
                ? av_seek_frame(format, -1, 0, AVSEEK_FLAG_BYTE)
                : seekFormat(stream: index, to: target, flags: AVSEEK_FLAG_BACKWARD)
            guard code >= 0 else { throw error("av_seek_frame", code) }
        }
    }

    /// Moves the read position to media time `time` in `stream` (`ClockReader.seek`); at or before 0, to the start of
    /// the file.
    private func seekClock(to time: MediaTime, stream: Int) throws(FFmpegError) {
        guard let clock, var timeline = timeline.take() else { return }
        defer { self.timeline = timeline }
        if time <= MediaTime(value: 0, timescale: 1) {
            try clock.seek(byte: 0)
            timeline.restart(at: 0, time: timeline.segments.first?.start ?? timeline.origin)
        } else {
            try clock.seek(to: LibAV.timestamp(time, ClockTimeline.base), stream: stream, timeline: &timeline)
        }
    }

    /// Raw ADTS AAC, which libavformat cannot seek untimed: from the last indexed frame at or before `time`, reads to
    /// the frame that covers it, indexing frames on the way (libavformat's `seek_frame_generic`). Past the end, reads to
    /// the end.
    private func seekADTS(to time: MediaTime) throws(FFmpegError) {
        guard let entry = adts?.entry(atOrBefore: time) else { return }
        let code = av_seek_frame(format, -1, entry.position, AVSEEK_FLAG_BYTE)
        guard code >= 0 else { throw io.error("av_seek_frame", code) }
        adts?.restart(at: entry)
        while let packet = try readFromFormat() {
            if let pts = packet.pts, let duration = packet.duration, pts + duration <= time { continue }
            ahead.append(packet)
            return
        }
    }

    /// Moves the read position back from the cluster the seek landed on (the index entry libavformat's Matroska demuxer
    /// takes) to a keyframe at least `SubtitlePreroll.window` earlier, so subtitle blocks that started before it come
    /// again; `preroll` drops the rest.
    private func seekBackForSubtitles(stream index: Int, target: Int64) throws(FFmpegError) {
        guard let stream = format.pointee.streams[index], let first = avformat_index_get_entry(stream, 0),
              let landing = avformat_index_get_entry_from_timestamp(stream, max(target, first.pointee.timestamp), AVSEEK_FLAG_BACKWARD)
        else { return }
        // Copied: seeking may grow the index and move its entries.
        let (landingTime, landingPosition) = (landing.pointee.timestamp, landing.pointee.pos)
        let window = LibAV.timestamp(SubtitlePreroll.window, timeBases[index])
        guard let start = avformat_index_get_entry_from_timestamp(
            stream, max(landingTime - window, first.pointee.timestamp), AVSEEK_FLAG_BACKWARD
        ), start.pointee.pos < landingPosition, let landingAt = LibAV.time(landingTime, timeBases[index]) else { return }
        guard av_seek_frame(format, Int32(index), start.pointee.timestamp, AVSEEK_FLAG_BACKWARD) >= 0 else {
            // Back to the landing keyframe, without the earlier subtitles.
            let code = av_seek_frame(format, Int32(index), landingTime, AVSEEK_FLAG_BACKWARD)
            guard code >= 0 else { throw io.error("av_seek_frame", code) }
            return
        }
        preroll.start(landingAt: landingAt, position: landingPosition, timeBases: timeBases)
    }

    /// `av_seek_frame` to media time `time` in `stream`.
    private func seekFormat(stream index: Int, to time: MediaTime, flags: Int32) -> Int32 {
        let timestamp = isHLS
            ? hlsTimeline.timestamp(time, stream: index, in: format)
            : LibAV.timestamp(time, timeBases[index])
        return av_seek_frame(format, Int32(index), timestamp, flags)
    }

    /// The error for a failed call; a URL the container names may have caused it (`MediaOpenerIO`).
    private func error(_ function: String, _ code: Int32) -> FFmpegError {
        io.error(function, code, otherSource: openerIO.failure)
    }

    private func seekStream() -> Int {
        let candidates = tracks.filter { enabled[$0.index] }
        let video = candidates.first { if case .video = $0.format { true } else { false } }
        return (video ?? candidates.first ?? tracks.first)?.index ?? 0
    }
}

// MARK: Opening

extension FFmpegDemuxer {
    /// The URL libavformat gets, against which the hls demuxer resolves those its playlists name. Without the query,
    /// which relative URLs drop anyway and which would hide the extension from libavformat's probes.
    static func formatURL(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return url.lastPathComponent }
        components.query = nil
        components.fragment = nil
        return components.string ?? url.lastPathComponent
    }

    /// Reads ahead while the container may still announce streams (`AVFMTCTX_NOHEADER`: FLV, MPEG-TS) or a track lacks
    /// what only packets carry, to at most `readAheadLimit` packets; a track still lacking it then stays as is:
    /// - VP9: MP4 keeps only the color of `vpcC`, Matroska none of it, so the format comes from the first keyframe's
    ///   header.
    /// - MPEG-2: Matroska, MP4, and MPEG-TS files may lack the sequence header the chroma format (and in MPEG-TS the
    ///   size and color) comes from; the first keyframe has it.
    /// - H.264 / HEVC without a record (MPEG-TS, AVI): made from the first parameter sets in the stream.
    /// - Audio without sample rate or channels (AAC in MPEG-TS): from decoding the first packet.
    /// - MPEG-TS private streams (type 0x06) without a descriptor (`probesPrivateStreams`): libavformat finds the codec
    ///   by probing the content (ADTS AAC, as FFmpeg's M2TS muxer writes it) before it returns their first packet.
    ///   Other containers' `BIN_DATA` streams may never return one (MP4 chapter tracks are discarded).
    private func completeTracks(probesPrivateStreams: Bool) throws(FFmpegError) {
        var pending = Set<Int>()
        func discover() {
            while tracks.count < enabled.count, let stream = format.pointee.streams[tracks.count] {
                let track = TrackMapping.track(stream, container: format)
                let isProbed = probesPrivateStreams && stream.pointee.codecpar.pointee.codec_id == AV_CODEC_ID_BIN_DATA
                // Discarded (another HLS variant's): its packets never come.
                if Self.lacksPacketFacts(track) || isProbed, stream.pointee.discard != AVDISCARD_ALL {
                    pending.insert(track.index)
                }
                tracks.append(track)
            }
        }
        // The hls demuxer read each variant's first segment while opening; it would stay announcing with MPEG-TS segments.
        func announcing() -> Bool { !isHLS && format.pointee.ctx_flags & AVFMTCTX_NOHEADER != 0 }
        discover()
        guard !pending.isEmpty || announcing() else { return }
        _ = try readAhead(limit: Self.readAheadLimit) { packet in
            discover()
            let index = packet.trackIndex
            if pending.contains(index), complete(index, from: packet) { pending.remove(index) }
            return pending.isEmpty && !announcing()
        }
    }

    /// Soft telecine's film rate and field grid (`SoftTelecine`) from a candidate's first frames: in MPEG-TS the packets
    /// read ahead, which `openTimeline` reads again; elsewhere the index.
    private func findSoftTelecine(readsAhead: Bool) throws(FFmpegError) {
        for index in tracks.indices {
            guard case .video(let video) = tracks[index].format, let fieldRate = SoftTelecine.fieldRate(of: video),
                  let stream = format.pointee.streams[index] else { continue }
            var read = ahead.count { $0.trackIndex == index }
            if readsAhead, read < SoftTelecine.sampleFrames {
                _ = try readAhead(limit: Self.readAheadLimit) { packet in
                    if packet.trackIndex == index { read += 1 }
                    return read >= SoftTelecine.sampleFrames
                }
            }
            let durations = readsAhead
                ? SoftTelecine.durations(of: ahead, track: index) : SoftTelecine.indexedDurations(stream, base: timeBases[index])
            guard SoftTelecine.isThreeTwo(durations, fieldRate: fieldRate) else { continue }
            tracks[index].format = .video(SoftTelecine.applied(to: video, fieldRate: fieldRate))
        }
    }

    private static func lacksPacketFacts(_ track: Track) -> Bool {
        switch track.format {
        case .video(let format):
            switch format.codec {
            case .vp9, .av1: true
            case .mpeg2Video: format.chromaFormat == nil
            case .h264, .hevc: format.extradata.isEmpty
            default: false
            }
        case .audio(let format):
            format.sampleRate <= 0 || format.channelCount <= 0
        default:
            false
        }
    }

    /// Fills in track `index` from `packet`; `false` if the packet lacks it.
    private func complete(_ index: Int, from packet: Packet) -> Bool {
        guard let stream = format.pointee.streams[index] else { return true }
        switch tracks[index].format {
        case .video(var video):
            switch video.codec {
            case .vp9:
                guard packet.isKeyframe, let header = VP9Header(packet: packet.bytes) else { return false }
                let hasRange = stream.pointee.codecpar.pointee.color_range != AVCOL_RANGE_UNSPECIFIED
                video = TrackMapping.vp9(video, header: header, hasRange: hasRange)
            case .av1:
                guard packet.isKeyframe else { return false }
                // Without a sequence header in band, the av1C record's stays.
                if let header = AV1Header(obus: packet.bytes) {
                    let hasRange = stream.pointee.codecpar.pointee.color_range != AVCOL_RANGE_UNSPECIFIED
                    video = TrackMapping.av1(video, header: header, hasRange: hasRange)
                }
            case .mpeg2Video:
                guard packet.isKeyframe, let chroma = MPEG2Header.chromaFormat(packet.bytes) else { return false }
                (video.chromaFormat, video.chromaBitDepth) = (chroma, 8)
                if video.size.isEmpty, let size = MPEG2Header.size(packet.bytes) { video.size = size }
                video.color = MPEG2Header.color(packet.bytes, filling: video.color)
                video.frameRate = MPEG2Header.frameRate(packet.bytes) ?? video.frameRate
                video.fieldOrder = video.fieldOrder ?? MPEG2Header.fieldOrder(packet.bytes)
                video = CodecSampling.fillingChromaLocation(video)
            default:
                // Rewritten to 4-byte lengths by `converter`.
                let units = LengthPrefixedUnits(packet.bytes).map { Array(packet.bytes[$0])[...] }
                guard let record = ParameterSets.record(codec: video.codec, units: units),
                      case .video(let made) = TrackMapping.track(stream, container: format, record: record).format else { return false }
                video = made
            }
            // Neither the container (MPEG-TS) nor the bitstream gave one: the packet's duration, as libavformat's parser
            // timed it.
            if video.frameRate == nil, let duration = packet.duration, duration.value > 0, duration.value <= Int64(Int32.max) {
                video.frameRate = FrameRate(duration.timescale, Int32(duration.value))
            }
            tracks[index].format = .video(video)
            return true
        case .audio(var audio):
            guard let (sampleRate, layout) = LibAV.audioParameters(audio.codec, packet.bytes) else { return false }
            (audio.sampleRate, audio.channelLayout) = (sampleRate, layout)
            tracks[index].format = .audio(audio)
            return true
        case .subtitle:
            return true
        case .other:
            // Still `BIN_DATA`: the probe failed, the track stays as is. Of the demuxers built, only aac and mp3 identify
            // streams, both audio.
            let probed = TrackMapping.track(stream, container: format)
            guard case .audio = probed.format else { return true }
            tracks[index] = probed
            return !Self.lacksPacketFacts(probed) || complete(index, from: packet)
        }
    }

    /// Starts media time at the earliest packet read while opening (libavformat's `start_time`) and cuts the file into
    /// clock segments (`ClockReader.scan`), whose end is the duration if the header has none, as
    /// `avformat_find_stream_info` would estimate it. Then reads again from the start: the packets read ahead predate
    /// the timeline.
    private func openTimeline() throws(FFmpegError) {
        var isMedia = tracks.map { track in
            switch track.format {
            case .video, .audio: true
            case .subtitle, .other: false
            }
        }
        let video = tracks.first { if case .video = $0.format { true } else { false } }
        let media = (video ?? tracks.first { isMedia[$0.index] })?.index
        // Each program has its own PCR: only the sampled stream's program sets the timeline; the others follow it.
        var inProgram = Array(repeating: true, count: timeBases.count)
        let programs = UnsafeBufferPointer(start: format.pointee.programs, count: Int(format.pointee.nb_programs)).compactMap { program in
            program.map { UnsafeBufferPointer(start: $0.pointee.stream_index, count: Int($0.pointee.nb_stream_indexes)) }
        }
        if programs.count > 1, let media, let members = programs.first(where: { $0.contains(UInt32(media)) }) {
            for index in inProgram.indices { inProgram[index] = members.contains(UInt32(index)) }
            for index in isMedia.indices { isMedia[index] = isMedia[index] && inProgram[index] }
        }
        guard let first = ahead.filter({ inProgram[$0.trackIndex] }).compactMap({ packet in packet.pts.map { (index: packet.trackIndex, pts: $0) } })
            .min(by: { $0.pts < $1.pts })
        else { return }
        let base = timeBases[first.index]
        var timeline = ClockTimeline(origin: ClockTimeline.clock(LibAV.timestamp(first.pts, base), base), isMedia: isMedia)
        let clock = ClockReader(
            format: format, packet: packet, io: io, interrupt: interrupt, timeBases: timeBases, stream: media ?? first.index,
            size: avio_size(format.pointee.pb)
        )
        if clock.size > 0 { try clock.scan(into: &timeline, tailBytes: Self.tailBytes) }
        if tracks.allSatisfy({ $0.duration == nil }), let end = timeline.end, end > 0 {
            for index in tracks.indices { tracks[index].duration = LibAV.time(end, ClockTimeline.base) }
        }
        ahead.removeAll()
        try clock.seek(byte: 0)
        timeline.restart(at: 0, time: timeline.segments.first?.start ?? timeline.origin)
        self.timeline = timeline
        self.clock = clock
    }

    /// Raw ADTS AAC has no duration: estimated from the bit rate of the frames read ahead, up to `readAheadLimit`
    /// packets (libavformat's `estimate_timings_from_bit_rate`); exact when they reach the end of the file.
    private func estimateADTSDuration() throws(FFmpegError) {
        guard tracks.count == 1 else { return }
        let limit = Self.readAheadLimit - ahead.count
        let read = ahead.count
        _ = try readAhead(limit: limit) { _ in false }
        let readToEnd = ahead.count - read < limit
        tracks[0].duration = adts?.duration(size: avio_size(format.pointee.pb), readToEnd: readToEnd)
    }

    /// Per-stream state of streams the container announced since the last call.
    private func addStreams() {
        while enabled.count < Int(format.pointee.nb_streams), let stream = format.pointee.streams[enabled.count] {
            timeBases.append(stream.pointee.time_base)
            enabled.append(true)
            // FLV announces a stream with its first packet, by when the record in its sequence header is in `extradata`.
            let isAnnexB = TrackMapping.isAnnexB(stream.pointee.codecpar.pointee)
            annexB.append(isAnnexB)
            if isAnnexB, converter == nil { converter = AnnexBConverter() }
            if isHLS { hlsTimeline.addStream(timeBase: stream.pointee.time_base) }
        }
    }
}
