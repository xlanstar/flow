import FlowMedia
import FlowModuleAPI
import libavformat
import libavutil

/// 3:2 soft telecine told from the first frames' durations (docs/architecture/engine.md#core-protocols): film at 2/5 of the
/// field rate, its frames lasting 3 and 2 fields in turn.
enum SoftTelecine {
    /// Frames to tell it from interlaced or progressive video, whose frames all last two fields.
    static let sampleFrames = 8

    /// The field rate of a stream whose frames may repeat a field: H.264 that signals each picture's fields
    /// (`pic_struct`), at twice its VUI rate; MPEG-2 other than `progressive_sequence`, at twice its sequence header's.
    /// `nil` for anything else.
    static func fieldRate(of format: VideoFormat) -> FrameRate? {
        let pairRate: FrameRate? = switch format.codec {
        case .h264:
            ParameterSets(codec: .h264, extradata: format.extradata).flatMap { $0.signalsPictureStructure ? $0.frameRate : nil }
        case .mpeg2Video where format.fieldOrder != .progressive:
            format.frameRate
        default:
            nil
        }
        guard let pairRate, let numerator = Int32(exactly: 2 * Int64(pairRate.numerator)) else { return nil }
        return FrameRate(numerator, pairRate.denominator)
    }

    /// Whether `durations` (at least `sampleFrames`, in decode order) are 2 or 3 fields of `fieldRate` each, as many of
    /// both within one.
    static func isThreeTwo(_ durations: [MediaTime], fieldRate: FrameRate) -> Bool {
        guard durations.count >= sampleFrames else { return false }
        let field = fieldRate.frameDuration.seconds
        var (two, three) = (0, 0)
        for duration in durations {
            let fields = duration.seconds / field
            if abs(fields - 2) < 0.05 {
                two += 1
            } else if abs(fields - 3) < 0.05 {
                three += 1
            } else {
                return false
            }
        }
        return three > 0 && abs(two - three) <= 1
    }

    /// The durations of track `track`'s first `sampleFrames` packets among `packets`.
    static func durations(of packets: [Packet], track: Int) -> [MediaTime] {
        packets.lazy.filter { $0.trackIndex == track }.prefix(sampleFrames).compactMap(\.duration)
    }

    /// The durations of `stream`'s first `sampleFrames` samples, from its index in decode order: MP4 and MOV index every
    /// sample; Matroska only keyframes, which never match.
    static func indexedDurations(_ stream: UnsafeMutablePointer<AVStream>, base: AVRational) -> [MediaTime] {
        let times = (0...sampleFrames).compactMap { avformat_index_get_entry(stream, Int32($0))?.pointee.timestamp }
        return zip(times, times.dropFirst()).compactMap { LibAV.time($1 - $0, base) }
    }

    /// `format` as soft telecine on `fieldRate`: the film's rate, and the field grid its frames fall on.
    static func applied(to format: VideoFormat, fieldRate: FrameRate) -> VideoFormat {
        var format = format
        format.frameRate = Int32(exactly: 5 * Int64(fieldRate.denominator)).map { FrameRate(2 * fieldRate.numerator, $0) }
        format.timeGrid = fieldRate
        return format
    }
}
