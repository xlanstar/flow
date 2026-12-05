import FlowMedia

/// Media time of raw ADTS AAC (docs/architecture/modules.md#ffmpeg). libavformat times its packets only after
/// `avformat_find_stream_info`, so each frame's header gives its length here, and a sparse index of frame positions lets
/// seeks start from the last indexed frame at or before the target. Control plane while opening, then the Demux thread.
struct ADTSTimeline {
    /// The least common multiple of every ADTS sampling frequency, as libavformat's aac demuxer: frame lengths are exact.
    static let timescale: Int32 = 28_224_000
    /// By `sampling_frequency_index` (ISO/IEC 14496-3 table 1.18).
    static let sampleRates: [Int64] = [96_000, 88_200, 64_000, 48_000, 44_100, 32_000, 24_000, 22_050, 16_000, 12_000, 11_025, 8000, 7350]
    /// Least time between index entries: a seek reads at most this much before the target.
    static let spacing = Int64(timescale)

    struct Entry: Equatable {
        /// File position of the frame.
        var position: Int64
        /// Its start, in `timescale` units.
        var time: Int64
    }

    /// In file order; the first is the first frame.
    private(set) var entries: [Entry]
    /// Where the frames read from the first one onward end, in `timescale` units and bytes: the start of the next.
    private(set) var end: Int64 = 0
    private(set) var endPosition: Int64

    /// `start`: where the first frame starts (libavformat's `data_offset`).
    init(start: Int64) {
        entries = [Entry(position: start, time: 0)]
        endPosition = start
    }

    /// Length of the frame `bytes`, in `timescale` units: its raw data blocks of 1024 samples each at the header's
    /// rate, which for implicitly signaled HE-AAC is the core's, half the decoded rate. `nil` if it is no ADTS frame.
    static func length(of bytes: UnsafeRawBufferPointer) -> Int64? {
        guard bytes.count >= 7, bytes[0] == 0xFF, bytes[1] & 0xF0 == 0xF0 else { return nil }
        let rateIndex = Int(bytes[2] >> 2 & 0x0F)
        guard rateIndex < sampleRates.count else { return nil }
        let blocks = Int64(bytes[6] & 0x03) + 1
        return blocks * 1024 * Int64(timescale) / sampleRates[rateIndex]
    }

    /// Times the frame `bytes` at file position `position`, the one after the last placed, and indexes it if it is
    /// past the indexed ones by `spacing`.
    mutating func place(_ bytes: UnsafeRawBufferPointer, at position: Int64) -> (pts: MediaTime, duration: MediaTime)? {
        guard let length = Self.length(of: bytes) else { return nil }
        let start = end
        if let last = entries.last, position > last.position, start >= last.time + Self.spacing {
            entries.append(Entry(position: position, time: start))
        }
        end = start + length
        endPosition = position + Int64(bytes.count)
        return (MediaTime(value: start, timescale: Self.timescale), MediaTime(value: length, timescale: Self.timescale))
    }

    /// The last entry at or before `time`; the first one before it.
    func entry(atOrBefore time: MediaTime) -> Entry {
        let target = time.converted(to: Self.timescale, rounding: .down).value
        var (low, high) = (0, entries.count)
        while low < high {
            let middle = (low + high) / 2
            if entries[middle].time > target { high = middle } else { low = middle + 1 }
        }
        return entries[max(low - 1, 0)]
    }

    /// Reading restarts from `entry`.
    mutating func restart(at entry: Entry) {
        end = entry.time
        endPosition = entry.position
    }

    /// The duration of a file of `size` bytes, from the bit rate of the frames read from the first one (libavformat's
    /// `estimate_timings_from_bit_rate`); exact when they reached the end.
    func duration(size: Int64, readToEnd: Bool) -> MediaTime? {
        guard let first = entries.first else { return nil }
        let read = endPosition - first.position
        guard end > 0, read > 0 else { return nil }
        if readToEnd { return MediaTime(value: end, timescale: Self.timescale) }
        let remaining = size - first.position
        guard remaining > 0 else { return nil }
        return MediaTime(seconds: Double(end) / Double(Self.timescale) * Double(remaining) / Double(read))
    }
}

/// Times the AAC frames after the first of an MPEG-TS PES, which alone carries a PTS: libavformat splits them but, as
/// with raw ADTS, cannot time them without `avformat_find_stream_info` (docs/architecture/modules.md#ffmpeg). One per
/// AAC stream, ADTS or LOAS / LATM; the Demux thread.
struct AACContinuation {
    enum Framing {
        case adts
        /// Stream type 0x11; each frame's length comes from the last StreamMuxConfig (`LATMFrame`).
        case latm
    }

    let framing: Framing
    /// Where the last frame ended; `nil` before a timed frame and after a seek.
    private(set) var end: MediaTime?
    /// LATM: the length of the last StreamMuxConfig's frames, which holds across seeks.
    private var latmLength: Int64?

    init(_ framing: Framing) {
        self.framing = framing
    }

    /// The frame `bytes`' start, `pts` if it has one, else where the last ended, and its length; `nil` if it is no frame
    /// of `framing`, or a LATM one before any StreamMuxConfig.
    mutating func place(_ bytes: UnsafeRawBufferPointer, pts: MediaTime?) -> (pts: MediaTime?, duration: MediaTime)? {
        guard let length = length(of: bytes) else { return nil }
        let duration = MediaTime(value: length, timescale: ADTSTimeline.timescale)
        let start = pts ?? end
        end = start.map { $0 + duration }
        return (start, duration)
    }

    mutating func reset() {
        end = nil
    }

    private mutating func length(of bytes: UnsafeRawBufferPointer) -> Int64? {
        switch framing {
        case .adts:
            return ADTSTimeline.length(of: bytes)
        case .latm:
            switch LATMFrame(bytes) {
            case .length(let length): latmLength = length
            case .sameConfig: break
            case nil: return nil
            }
            return latmLength
        }
    }
}
