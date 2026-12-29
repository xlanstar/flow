import Accelerate
import FlowModuleAPI

/// Keeps decoded PCM within full scale before the PCM ring (docs/architecture/audio.md#audio-graph): a downmix keeps each
/// source channel's level, so 5.1 can reach 2.4× full scale; lossy codecs also overshoot. Nothing after the ring lowers
/// it.
///
/// Each write takes one gain: `1 / peak` (at least `minimumGain`) if the write would exceed full scale, reached within
/// `attackSeconds` with the samples on the way clipped; otherwise the gain rises back to 1 at `releaseRate`. At gain 1
/// and within full scale it only scans the peak and passes the samples on. Allocation-free after `init`; the Audio
/// decode thread's.
final class PeakLimiter {
    static let attackSeconds = 0.001
    /// dB per second: back from a 7.1 downmix's worst case (−9.9 dB) in under 1 s.
    static let releaseRate = 12.0
    /// The lowest gain: −12 dB covers a 7.1 downmix's worst case (3.12×). A wilder peak, such as a corrupt packet's
    /// infinity, is left to the clip, so it cannot mute the audio after it.
    static let minimumGain: Float = 0.25
    /// Frames limited per call of `limit`'s `body`.
    static let chunkFrames = 1024

    private let channels: Int
    private let attackFrames: Int
    /// Gain factor per frame while releasing.
    private let releasePerFrame: Double
    private let scratch: UnsafeMutablePointer<Float>
    private var gain: Float = 1
    /// Whether samples were written since `reset`, so a gain change ramps from the last one.
    private var continues = false

    init(format: PCMFormat) {
        channels = format.channelCount
        attackFrames = max(Int(Self.attackSeconds * Double(format.sampleRate)), 1)
        releasePerFrame = pow(10, Self.releaseRate / 20 / Double(format.sampleRate))
        scratch = .allocate(capacity: Self.chunkFrames * channels)
    }

    deinit {
        scratch.deallocate()
    }

    /// At the start of a generation: nothing before it plays next to it.
    func reset() {
        gain = 1
        continues = false
    }

    /// Passes `samples` to `body` as they are, or limited in chunks of up to `chunkFrames`; stops when `body` returns
    /// `false`.
    func limit(_ samples: UnsafeBufferPointer<Float>, _ body: (UnsafeBufferPointer<Float>) -> Bool) {
        let frames = samples.count / channels
        guard let input = samples.baseAddress, frames > 0 else { return }
        var peak: Float = 0
        vDSP_maxmgv(input, 1, &peak, vDSP_Length(frames * channels))
        if gain == 1, peak <= 1 {
            continues = true
            _ = body(samples)
            return
        }
        let released = Float(min(Double(gain) * pow(releasePerFrame, Double(frames)), 1))
        // A NaN peak fails the comparison, so the gain stays finite.
        let target = peak * released > 1 ? max(1 / peak, Self.minimumGain) : released
        let from = continues ? gain : target
        // Falling within the attack; rising across the write, never above `1 / peak`.
        let rampFrames = target < from ? min(attackFrames, frames) : frames
        gain = target
        continues = true
        var start = 0
        while start < frames {
            let count = min(frames - start, Self.chunkFrames)
            apply(input + start * channels, frames: start..<(start + count), from: from, to: target, rampFrames: rampFrames)
            guard body(UnsafeBufferPointer(start: scratch, count: count * channels)) else { return }
            start += count
        }
    }

    /// Writes `frames` of the write, starting at `input`, to `scratch` at a gain going linearly from `from` at frame 0
    /// to `to` at `rampFrames`, then clips them to full scale.
    private func apply(_ input: UnsafePointer<Float>, frames: Range<Int>, from: Float, to: Float, rampFrames: Int) {
        let ramped = max(min(rampFrames, frames.upperBound) - frames.lowerBound, 0)
        if ramped > 0 {
            var step = (to - from) / Float(rampFrames)
            for channel in 0..<channels {
                var start = from + step * Float(frames.lowerBound)
                vDSP_vrampmul(input + channel, channels, &start, &step, scratch + channel, channels, vDSP_Length(ramped))
            }
        }
        if ramped < frames.count {
            var constant = to
            let offset = ramped * channels
            vDSP_vsmul(input + offset, 1, &constant, scratch + offset, 1, vDSP_Length((frames.count - ramped) * channels))
        }
        // Catches the attack's samples and the rounding of `1 / peak`.
        var low: Float = -1
        var high: Float = 1
        vDSP_vclip(scratch, 1, &low, &high, scratch, 1, vDSP_Length(frames.count * channels))
    }
}
