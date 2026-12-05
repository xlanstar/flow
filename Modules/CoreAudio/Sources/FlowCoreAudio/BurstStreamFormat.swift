import CoreAudio
import FlowModuleAPI

/// Where a device plays IEC 61937 bursts unaltered: one of its output streams and the non-mixable physical format whose
/// 16-bit words carry them (docs/architecture/audio.md#passthrough).
struct BurstStreamFormat {
    /// Index among the device's output streams, i.e. of the IO proc's output buffer.
    let streamIndex: Int
    let stream: AudioStreamID
    /// At the bursts' rate.
    let format: AudioStreamBasicDescription

    /// The best format among `streams` (each with its available physical formats) for `bursts`, `nil` if none: 16-bit
    /// native-endian words at the bursts' rate and channel count, IEC 60958 framed AC-3 (`kAudioFormat60958AC3`, which
    /// mpv uses for every IEC 61937 codec) before non-mixable integer PCM. Mixable formats are never chosen: the HAL may
    /// change their samples.
    static func choose(for bursts: PCMFormat, among streams: [(AudioStreamID, [AudioStreamRangedDescription])]) -> Self? {
        guard bursts.passthrough != nil else { return nil }
        var best: (rank: Int, choice: Self)?
        for (index, (stream, formats)) in streams.enumerated() {
            for ranged in formats {
                guard let rank = rank(ranged, for: bursts), rank < best?.rank ?? .max else { continue }
                var format = ranged.mFormat
                format.mSampleRate = Double(bursts.sampleRate)
                best = (rank, Self(streamIndex: index, stream: stream, format: format))
            }
        }
        return best?.choice
    }

    /// 0 for IEC 60958 AC-3, 1 for non-mixable integer PCM, `nil` if `ranged` cannot carry `bursts`.
    private static func rank(_ ranged: AudioStreamRangedDescription, for bursts: PCMFormat) -> Int? {
        let format = ranged.mFormat
        let flags = format.mFormatFlags
        guard format.mBitsPerChannel == 16, Int(format.mChannelsPerFrame) == bursts.channelCount,
              flags & kAudioFormatFlagIsBigEndian == 0, takes(rate: Double(bursts.sampleRate), ranged)
        else { return nil }
        switch format.mFormatID {
        case kAudioFormat60958AC3:
            return 0
        case kAudioFormatLinearPCM
            where flags & kAudioFormatFlagIsNonMixable != 0 && flags & kAudioFormatFlagIsSignedInteger != 0
            && flags & kAudioFormatFlagIsFloat == 0:
            return 1
        default:
            return nil
        }
    }

    private static func takes(rate: Double, _ ranged: AudioStreamRangedDescription) -> Bool {
        if ranged.mFormat.mSampleRate == rate { return true }
        let range = ranged.mSampleRateRange
        return range.mMinimum <= rate && rate <= range.mMaximum
    }
}
