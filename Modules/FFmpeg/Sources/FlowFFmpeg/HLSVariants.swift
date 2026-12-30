import FlowMedia
import libavformat
import libavutil

/// A multivariant playlist's variants, which the hls demuxer lists as programs of their streams.
enum HLSVariants {
    /// Plays the variant with the highest bandwidth (mpv's `hls-bitrate=max`): discards the streams of the others before
    /// the first read, after which the hls demuxer no longer fetches their playlists. Returns the variant's streams;
    /// `nil` with one variant.
    static func choose(in format: UnsafeMutablePointer<AVFormatContext>) -> Set<Int>? {
        let programs = UnsafeBufferPointer(start: format.pointee.programs, count: Int(format.pointee.nb_programs)).compactMap(\.self)
        guard programs.count > 1, let best = programs.max(by: { bandwidth($0) < bandwidth($1) }) else { return nil }
        let variant = Set(UnsafeBufferPointer(start: best.pointee.stream_index, count: Int(best.pointee.nb_stream_indexes)).map(Int.init))
        for index in 0..<Int(format.pointee.nb_streams) where !variant.contains(index) {
            format.pointee.streams[index]?.pointee.discard = AVDISCARD_ALL
        }
        return variant
    }

    /// The core plays the default track of each kind: makes them `variant`'s, its own default first. WebVTT subtitle
    /// renditions become `.other`: the hls demuxer ignores `X-TIMESTAMP-MAP`, so unless the media's clock starts at 0,
    /// their cues come too early or are dropped.
    static func tracks(_ tracks: [Track], variant: Set<Int>?) -> [Track] {
        var tracks = tracks
        for index in tracks.indices {
            if case .subtitle = tracks[index].format { tracks[index].format = .other }
        }
        guard let variant else { return tracks }
        let isVideo: (Track) -> Bool = { if case .video = $0.format { true } else { false } }
        let isAudio: (Track) -> Bool = { if case .audio = $0.format { true } else { false } }
        for isKind in [isVideo, isAudio] {
            let candidates = tracks.indices.filter { isKind(tracks[$0]) }
            let inVariant = candidates.filter(variant.contains)
            guard let chosen = inVariant.first(where: { tracks[$0].isDefault }) ?? inVariant.first else { continue }
            for index in candidates { tracks[index].isDefault = index == chosen }
        }
        return tracks
    }

    /// The `BANDWIDTH` of a variant's `EXT-X-STREAM-INF`.
    private static func bandwidth(_ program: UnsafeMutablePointer<AVProgram>) -> Int64 {
        guard let entry = av_dict_get(program.pointee.metadata, "variant_bitrate", nil, 0), let value = entry.pointee.value else { return 0 }
        return Int64(String(cString: value)) ?? 0
    }
}
