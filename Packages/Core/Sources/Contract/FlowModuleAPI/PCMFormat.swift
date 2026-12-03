public import FlowMedia

/// Decoded audio carried by the PCM ring: interleaved native-endian Float32 samples.
///
/// The `AudioOutput` chooses it; audio decoders resample to it.
public struct PCMFormat: Sendable, Equatable {
    /// Frames per second.
    public var sampleRate: Int
    public var channelCount: Int
    /// For passthrough (PLAY-16), the codec whose IEC 61937 bursts the samples carry; `nil` for decoded audio. Each
    /// 16-bit word of the burst stream is one sample, `Float(word) / 32768`, which Float32 holds exactly. Nothing between
    /// the packer and the device may change a sample: no gain, mixing, resampling, or time-stretch.
    public var passthrough: CodecID?

    public init(sampleRate: Int, channelCount: Int, passthrough: CodecID? = nil) {
        precondition(sampleRate > 0 && channelCount > 0, "PCMFormat must be positive")
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.passthrough = passthrough
    }

    /// Nanoseconds spanned by `frames`.
    @inlinable
    public func nanoseconds(forFrames frames: Int64) -> Int64 {
        Int64(sampleRate).dividingFullWidth(frames.multipliedFullWidth(by: 1_000_000_000)).quotient
    }

    /// Whole frames in `nanoseconds` (rounded down).
    @inlinable
    public func frames(forNanoseconds nanoseconds: Int64) -> Int64 {
        Int64(1_000_000_000).dividingFullWidth(nanoseconds.multipliedFullWidth(by: Int64(sampleRate))).quotient
    }
}
