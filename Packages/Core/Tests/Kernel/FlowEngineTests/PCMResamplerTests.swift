@_spi(Benchmark) @testable import FlowEngine
import Foundation
import Testing

/// The Audio render thread's resampler: quality, continuity on entering and leaving, faults, and the heard position.
@Suite(.timeLimit(.minutes(1)))
struct PCMResamplerTests {
    /// Stereo source whose frame `n` is `signal(n)` on the left and `−signal(n) / 2` on the right; counts what is pulled
    /// and can run dry.
    final class Source {
        let signal: (Int) -> Double
        private(set) var pulled = 0
        /// Frames left before it runs dry.
        var available = Int.max

        init(_ signal: @escaping (Int) -> Double) {
            self.signal = signal
        }

        func pull(_ buffer: UnsafeMutablePointer<Float>, _ frames: Int) -> Int {
            let count = min(frames, available)
            for index in 0..<count {
                let value = signal(pulled + index)
                buffer[index * 2] = Float(value)
                buffer[index * 2 + 1] = Float(-value / 2)
            }
            pulled += count
            available -= count
            return count
        }
    }

    /// Source frame `n` is `n`, so an output frame's left value is the source position it was heard at.
    static func ramp() -> Source {
        Source { Double($0) }
    }

    static let sampleRate = 48_000.0

    static func sine(_ frequency: Double) -> Source {
        Source { sin(2 * .pi * frequency * Double($0) / sampleRate) }
    }

    let resampler = PCMResampler(channelCount: 2)

    /// Renders `frames` frames in one call; returns the left channel and what `render` reported.
    func render(_ source: Source, frames: Int, ratio: Double?) -> (left: [Float], rendered: PCMResampler.Rendered) {
        var output = [Float](repeating: .nan, count: frames * 2)
        let rendered = output.withUnsafeMutableBufferPointer { buffer in
            // swiftlint:disable:next force_unwrapping - Non-empty array.
            resampler.render(into: buffer.baseAddress!, frameCount: frames, ratio: ratio, pull: source.pull)
        }
        #expect(zip(output, output.dropFirst()).enumerated().allSatisfy { $0.offset.isMultiple(of: 2) ? $0.element.1 == -$0.element.0 / 2 : true },
                "The right channel is the left one's own")
        return (stride(from: 0, to: output.count, by: 2).map { output[$0] }, rendered)
    }

    /// Steps between consecutive values of a ramp's output: the source frames each output frame advanced.
    static func steps(_ values: [Float]) -> [Float] {
        zip(values, values.dropFirst()).map { $1 - $0 }
    }

    /// The largest deviation of a ramp's output steps from one frame: a lost frame makes it 1, a repeated one too.
    static func worstStep(_ values: [Float]) -> Float {
        steps(values).map { abs($0 - 1) }.max() ?? 0
    }

    /// A fault leaves at the nearest whole frame: at most half a frame more than the ratio's own step.
    static func faultJump(_ ratio: Double) -> Float {
        Float(0.5 + abs(ratio - 1) + 1e-3)
    }

    @Test func withoutARatioTheSourcePassesThroughUntouched() {
        let source = Self.ramp()
        let (left, rendered) = render(source, frames: 700, ratio: nil)
        #expect(left == (0..<700).map(Float.init))
        #expect(rendered == PCMResampler.Rendered(filled: 700, faulted: false))
        #expect(resampler.isDirect && resampler.position == 700 && source.pulled == 700)
    }

    /// A 1 kHz sine resampled at `ratio` is the sine at `ratio` kHz per output rate, with the noise and distortion
    /// (everything but that sine, so also above 20 kHz) at least 90 dB below it. Measured: 93.5 dB, limited by the
    /// filter's passband ripple, which varies with the phase.
    @Test(arguments: [0.989, 1.001, 1.012])
    func sineShiftsInFrequencyAndStaysClean(ratio: Double) {
        let frequency = 1000.0
        let source = Self.sine(frequency)
        let lead = 1024
        _ = render(source, frames: lead, ratio: nil)
        var output: [Float] = []
        for _ in 0..<4 {
            output += render(source, frames: 1024, ratio: ratio).left
        }
        // Heard at source frame `lead + m × ratio`: the sine at `frequency × ratio` per output frame.
        let omega = 2 * .pi * frequency / Self.sampleRate
        let phases = output.indices.map { omega * (Double(lead) + Double($0) * ratio) }
        // Least squares of a·sin + b·cos at that frequency; the residual is noise and distortion.
        var (ss, sc, cc, ys, yc) = (0.0, 0.0, 0.0, 0.0, 0.0)
        for (value, phase) in zip(output, phases) {
            let (sine, cosine, y) = (sin(phase), cos(phase), Double(value))
            ss += sine * sine
            sc += sine * cosine
            cc += cosine * cosine
            ys += y * sine
            yc += y * cosine
        }
        let determinant = ss * cc - sc * sc
        let a = (ys * cc - yc * sc) / determinant
        let b = (yc * ss - ys * sc) / determinant
        var signal = 0.0
        var noise = 0.0
        for (value, phase) in zip(output, phases) {
            let fitted = a * sin(phase) + b * cos(phase)
            signal += fitted * fitted
            noise += (Double(value) - fitted) * (Double(value) - fitted)
        }
        let snr = 10 * log10(signal / noise)
        #expect(snr >= 90, "SNR \(snr) dB")
        #expect(abs(20 * log10(hypot(a, b))) < 0.001, "Unity gain at 1 kHz")
        #expect(abs(b) < 1e-4, "No time offset: heard where `position` says")
    }

    /// Ramp in, follow, slew out, drain, and continue direct: every output frame advances the source by the ratio in use,
    /// and the source frames consumed are exactly the output frames plus the whole frames the ratio gained.
    /// Ratios exact in binary, so the frames gained are exact: following frames × (ratio − 1), rounded to the nearest frame.
    static let followed: [(ratio: Double, following: Int, gained: Int)] = [
        (1 + 1.0 / 256, 100, 0), (1 + 1.0 / 256, 200, 1), (1 - 1.0 / 128, 1000, -8), (1 - 1.0 / 128, 1100, -9),
    ]

    @Test(arguments: followed)
    func enteringAndLeavingLoseOrRepeatNoFrame(ratio: Double, following: Int, gained: Int) {
        let source = Self.ramp()
        var left = render(source, frames: 300, ratio: nil).left
        left += render(source, frames: following, ratio: ratio).left
        #expect(!resampler.isDirect)
        #expect(source.pulled == 300 + following + Int((Double(following) * (ratio - 1)).rounded(.down)) + PCMResampler.lookAheadFrames)
        // Slewing onto a whole frame takes at most 500 output frames; then the look-ahead plays and direct resumes.
        left += render(source, frames: 1000, ratio: nil).left
        #expect(resampler.isDirect)
        let total = 300 + following + 1000
        #expect(source.pulled == total + gained)
        #expect(resampler.position == Double(total + gained))
        #expect(left.last == Float(total + gained - 1), "The last frame is the last source frame, played direct")

        let steps = Self.steps(left)
        #expect(steps[..<299].allSatisfy { $0 == 1 }, "Direct before entering")
        let worst = Self.worstStep(left)
        #expect(worst <= Float(abs(ratio - 1) + 1e-3), "Every step within the ratio in use: worst \(worst)")
        #expect(steps.suffix(400).allSatisfy { $0 == 1 }, "Direct after leaving")
    }

    /// Entering pulls the look-ahead once: the frames from the position on that the filter reads, and no more.
    @Test func enteringPullsTheLookAheadOnce() {
        let source = Self.ramp()
        _ = render(source, frames: 300, ratio: nil)
        let (left, _) = render(source, frames: 1, ratio: 0.99)
        #expect(abs(left[0] - 300) < 0.01, "Continues at the next frame")
        #expect(source.pulled == 300 + PCMResampler.lookAheadFrames)
        #expect(abs(resampler.position - 300.99) < 1e-6)
    }

    /// Positions are exact, so the output is the same however the frames are split into calls, including calls longer
    /// than a chunk.
    @Test func anyFrameCountRendersTheSameOutput() {
        let counts = [3, 1500, 1, 512, 513, 777, 2048]
        let whole = PCMResamplerTests()
        let expected = whole.render(Self.sine(997), frames: counts.reduce(0, +), ratio: 1.0057).left
        let source = Self.sine(997)
        let split = counts.flatMap { render(source, frames: $0, ratio: 1.0057).left }
        #expect(split == expected)
        #expect(resampler.position == whole.resampler.position)
    }

    /// The position counts source frames from the last flush; output frame `m` is heard at `position` before it.
    @Test func positionIsWhereEachFrameIsHeard() {
        let ratio = 0.9917
        let frequency = 3000.0
        let source = Self.sine(frequency)
        _ = render(source, frames: 64, ratio: nil)
        var worst = 0.0
        for _ in 0..<600 {
            let position = resampler.position
            let value = Double(render(source, frames: 1, ratio: ratio).left[0])
            worst = max(worst, abs(value - sin(2 * .pi * frequency * position / Self.sampleRate)))
        }
        #expect(worst < 1e-4, "Worst error \(worst)")
        // The ratio is held to 2⁻³² of a frame.
        let expected = 64 + 600 * ratio
        #expect(abs(resampler.position - expected) < 1e-6)
        #expect(resampler.pulledFrames - resampler.frame == PCMResampler.lookAheadFrames, "The look-ahead is pulled but not yet heard")
    }

    @Test(arguments: [1.014, 0.986, 2, .nan, .infinity])
    func ratioOutsideTheBandFaultsToDirect(ratio: Double) {
        let source = Self.ramp()
        let (left, rendered) = render(source, frames: 600, ratio: ratio)
        #expect(rendered == PCMResampler.Rendered(filled: 600, faulted: true))
        #expect(resampler.isDirect)
        #expect(left == (0..<600).map(Float.init), "Direct, untouched")
    }

    /// The band is the 1.2% video speed band compounded with 0.1% drift.
    @Test(arguments: [1.012 * 1.001, 0.988 * 0.999])
    func ratioAtTheBandEdgeResamples(ratio: Double) {
        let source = Self.ramp()
        _ = render(source, frames: 100, ratio: nil)
        let (left, rendered) = render(source, frames: 600, ratio: ratio)
        #expect(!rendered.faulted && !resampler.isDirect)
        #expect(abs(Double(left.last ?? 0) - (100 + 599 * ratio)) < 0.01)
    }

    /// While resampling, a fault plays the pulled frames from the nearest whole frame: at most half a frame skipped or
    /// repeated in time, no source frame lost or repeated.
    @Test(arguments: [300, 50])
    func faultLeavesAtTheNearestWholeFrame(following: Int) {
        let ratio = 1.0101
        let source = Self.ramp()
        var left = render(source, frames: 100, ratio: nil).left
        left += render(source, frames: following, ratio: ratio).left
        let heard = resampler.position
        resampler.fault()
        let after = render(source, frames: 200, ratio: nil)
        left += after.left
        #expect(!after.rendered.faulted, "Faulting is the caller's; this render only drains")
        #expect(resampler.isDirect)
        #expect(after.left[0] == Float(heard.rounded()))
        #expect(Self.worstStep(left) <= Self.faultJump(ratio))
        #expect(source.pulled == Int(heard.rounded()) + 200)
    }

    @Test func outOfBandRatioWhileResamplingFaults() {
        let source = Self.ramp()
        var left = render(source, frames: 100, ratio: nil).left
        left += render(source, frames: 333, ratio: 1.0042).left
        let heard = resampler.position
        let after = render(source, frames: 300, ratio: 1.02)
        left += after.left
        #expect(after.rendered.faulted && resampler.isDirect)
        #expect(after.left[0] == Float(heard.rounded()))
        #expect(Self.worstStep(left) <= Self.faultJump(1.0042))
    }

    /// A source that runs dry while resampling faults: what it supplied plays out direct, then silence.
    @Test func sourceRunningDryWhileResamplingFaults() {
        let source = Self.ramp()
        _ = render(source, frames: 100, ratio: nil)
        _ = render(source, frames: 500, ratio: 1.003)
        source.available = 600
        let (left, rendered) = render(source, frames: 1024, ratio: 1.003)
        #expect(rendered.faulted && resampler.isDirect)
        let supplied = source.pulled
        let played = left.prefix(rendered.filled)
        #expect(played.last == Float(supplied - 1), "Every supplied frame plays")
        #expect(left.suffix(1024 - rendered.filled).allSatisfy { $0 == 0 })
        #expect(Self.worstStep(Array(played)) <= Self.faultJump(1.003))
    }

    @Test func sourceRunningDryWhileEnteringPlaysWhatCame() {
        let source = Self.ramp()
        source.available = 110
        _ = render(source, frames: 100, ratio: nil)
        let (left, rendered) = render(source, frames: 64, ratio: 1.001)
        #expect(rendered == PCMResampler.Rendered(filled: 10, faulted: true))
        #expect(left.prefix(10) == (100..<110).map(Float.init)[...])
        #expect(resampler.isDirect && resampler.position == 110)
    }

    @Test func sourceRunningDryWhileDirectFillsSilence() {
        let source = Self.ramp()
        source.available = 30
        let (left, rendered) = render(source, frames: 64, ratio: nil)
        #expect(rendered == PCMResampler.Rendered(filled: 30, faulted: false))
        #expect(left == (0..<30).map(Float.init) + Array(repeating: 0, count: 34))
    }

    /// After a flush, positions count from 0 and the filter hears silence before the new source, not the old one.
    @Test func flushDropsTheLookAheadAndTheHistory() {
        let old = Source { _ in 100 }
        // Past a chunk, so the history in front of the window is the old source's.
        _ = render(old, frames: 300, ratio: 1.002)
        _ = render(old, frames: 300, ratio: 1.002)
        resampler.flush()
        #expect(resampler.isDirect && resampler.position == 0 && resampler.pulledFrames == 0)
        let source = Source { _ in 1 }
        let (left, _) = render(source, frames: 64, ratio: 1.002)
        // The step into the new source overshoots by about 2%; the old one would add about 2.
        #expect(left.allSatisfy { $0 <= 1.05 }, "No leak of the old source: max \(left.max() ?? 0)")
        #expect(left[0] < 0.99, "The filter's first half hears silence")
        #expect(source.pulled == 64 + PCMResampler.lookAheadFrames + Int((64 * 0.002).rounded(.down)))
    }
}
