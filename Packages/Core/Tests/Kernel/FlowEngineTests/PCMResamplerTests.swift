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

    /// The least that everything but the tone stays below it in `sweepStaysClean`, by frequency: measured at both ratios
    /// within 0.01 dB of each other, 105.8, 93.5, 92.7, 93.0, 91.4 and 86.8 dB, limited by the passband ripple and, at
    /// the top, by the images.
    static let sweepFloors: [Double: Double] = [100: 105, 1000: 93, 5000: 92, 10_000: 92.5, 15_000: 91, 19_000: 86.5]

    /// Stereo sines across the band at ratios near 1 (23.976p on 60 Hz plays 0.1% fast, drift correction moves it):
    /// everything but the tone at `ratio` times its frequency (noise, distortion, images) stays below it by
    /// `sweepFloors`.
    @Test(arguments: [0.999, 1.001], [100.0, 1000, 5000, 10_000, 15_000, 19_000])
    func sweepStaysClean(ratio: Double, frequency: Double) throws {
        let source = Self.sine(frequency)
        _ = render(source, frames: 1024, ratio: nil)
        let start = resampler.position
        var output: [Float] = []
        for _ in 0..<4 {
            output += render(source, frames: 1024, ratio: ratio).left
        }
        let omega = 2 * .pi * frequency / Self.sampleRate
        let basis = output.indices.map { index in
            let phase = omega * (start + Double(index) * ratio)
            return [sin(phase), cos(phase)]
        }
        let fit = Self.leastSquares(basis, output.map(Double.init))
        var signal = 0.0
        var noise = 0.0
        for (value, row) in zip(output, basis) {
            let fitted = fit[0] * row[0] + fit[1] * row[1]
            signal += fitted * fitted
            noise += (Double(value) - fitted) * (Double(value) - fitted)
        }
        let clean = 10 * log10(signal / noise)
        let floor = try #require(Self.sweepFloors[frequency])
        #expect(clean >= floor, "\(clean) dB")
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

    /// The band is the 1.2% video speed band compounded with the 0.05% catch-up slew and 0.1% drift.
    @Test(arguments: [1.012 * 1.0005 * 1.001, 0.988 * 0.9995 * 0.999])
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

    /// The ratio changes every call, as drift correction does, by jumps across the band and by small slews, whatever the
    /// frame count: every step is within the ratio in use, the position is the sum of each call's frames times its
    /// ratio (as held in fixed point), the look-ahead stays pulled ahead, and after leaving the pulled frames are exactly
    /// those heard. A ramp that restarts every 2048 frames keeps the values exact in `Float`; steps heard near a restart
    /// are skipped, as the filter smears it.
    @Test(arguments: [1, 15, 16, 17, 511, 512, 513, 1024, 4096])
    func aRatioThatChangesEveryCall(frameCount: Int) {
        let source = Source { Double($0 % 2048) }
        let ratios = [1.012, 0.988, 1.0121, 0.9879, 1, 1.0001, 1.0002, 1.0003, 0.9999, 0.9998, 1.012 * 1.001, 0.988 * 0.999]
        let calls = max(ratios.count, 12_000 / frameCount)
        var left = render(source, frames: 100, ratio: nil).left
        var heard = (0..<100).map(Double.init)
        for call in 0..<calls {
            let ratio = ratios[call % ratios.count]
            let start = resampler.position
            left += render(source, frames: frameCount, ratio: ratio).left
            heard += (0..<frameCount).map { start + Double($0) * ratio }
            #expect(resampler.pulledFrames - resampler.frame == PCMResampler.lookAheadFrames)
        }
        let expected = 100 + (0..<calls).reduce(0.0) { sum, call in
            sum + Double(frameCount) * (1 + ((ratios[call % ratios.count] - 1) * 4_294_967_296).rounded() / 4_294_967_296)
        }
        #expect(abs(resampler.position - expected) < 1e-6)
        let clear = { (position: Double) in (24.0...2023).contains(position.truncatingRemainder(dividingBy: 2048)) }
        let worst = left.indices.dropFirst().filter { clear(heard[$0 - 1]) && clear(heard[$0]) }.map { abs(left[$0] - left[$0 - 1] - 1) }.max() ?? 0
        #expect(worst <= Float(1.012 * 1.001 - 1 + 1e-3), "Worst step \(worst)")
        _ = render(source, frames: 2000, ratio: nil)
        #expect(resampler.isDirect)
        #expect(Double(source.pulled) == resampler.position)
    }

    /// A ratio again while draining the look-ahead: the drain finishes, then it enters again, continuously.
    @Test func reenteringWhileDraining() {
        let source = Self.ramp()
        var left = render(source, frames: 300, ratio: nil).left
        // A fraction of 100/256 after 100 frames slews out in 391 frames; 400 leave 8 of the look-ahead to drain.
        left += render(source, frames: 100, ratio: 1 + 1.0 / 256).left
        left += render(source, frames: 400, ratio: nil).left
        #expect(!resampler.isDirect)
        left += render(source, frames: 300, ratio: 1.002).left
        #expect(!resampler.isDirect)
        #expect(Self.worstStep(left) <= Float(1.0 / 256 + 1e-3))
        #expect(resampler.pulledFrames - resampler.frame == PCMResampler.lookAheadFrames)
        // Out on frame 791, the look-ahead drained to 808, then 292 frames at the ratio.
        #expect(abs(resampler.position - (808 + 292 * 1.002)) < 1e-6)
    }

    /// A flush while slewing out or draining drops it all: direct from 0, the new source untouched.
    @Test(arguments: [100, 400])
    func flushWhileLeaving(leaving: Int) {
        let source = Self.ramp()
        _ = render(source, frames: 300, ratio: nil)
        _ = render(source, frames: 100, ratio: 1 + 1.0 / 256)
        _ = render(source, frames: leaving, ratio: nil)
        #expect(!resampler.isDirect)
        resampler.flush()
        #expect(resampler.isDirect && resampler.position == 0 && resampler.pulledFrames == 0)
        let next = Self.ramp()
        let (left, rendered) = render(next, frames: 64, ratio: nil)
        #expect(left == (0..<64).map(Float.init) && !rendered.faulted)
    }

    /// Stereo has its own loops; three channels take the general ones. The same two channels come out bit for bit alike,
    /// entering, following a changing ratio, and leaving.
    @Test func stereoMatchesTheGeneralPath() {
        func run(channels: Int) -> [Float] {
            let resampler = PCMResampler(channelCount: channels)
            var pulled = 0
            let pull: (UnsafeMutablePointer<Float>, Int) -> Int = { buffer, count in
                for index in 0..<count {
                    let time = Double(pulled + index) / Self.sampleRate
                    let frame = [sin(2 * .pi * 997 * time), sin(2 * .pi * 15_013 * time), 0.25]
                    for channel in 0..<channels {
                        buffer[index * channels + channel] = Float(frame[channel])
                    }
                }
                pulled += count
                return count
            }
            var output: [Float] = []
            for (call, ratio) in [nil, 1.001, 0.9991, 1.0123, 1.0004, nil, nil].enumerated() {
                var chunk = [Float](repeating: .nan, count: (500 + call) * channels)
                // swiftlint:disable:next force_unwrapping - Non-empty array.
                chunk.withUnsafeMutableBufferPointer { _ = resampler.render(into: $0.baseAddress!, frameCount: 500 + call, ratio: ratio, pull: pull) }
                output += stride(from: 0, to: chunk.count, by: channels).flatMap { chunk[$0..<$0 + 2] }
            }
            return output
        }
        #expect(run(channels: 2) == run(channels: 3))
    }

    /// One channel: the sine at the ratio's frequency, heard where `position` says.
    @Test func mono() {
        let mono = PCMResampler(channelCount: 1)
        let frequency = 3000.0
        var pulled = 0
        let pull: (UnsafeMutablePointer<Float>, Int) -> Int = { buffer, count in
            for index in 0..<count {
                buffer[index] = Float(sin(2 * .pi * frequency * Double(pulled + index) / Self.sampleRate))
            }
            pulled += count
            return count
        }
        var output = [Float](repeating: .nan, count: 1)
        var worst = 0.0
        for call in 0..<700 {
            let position = mono.position
            // swiftlint:disable:next force_unwrapping - Non-empty array.
            output.withUnsafeMutableBufferPointer { _ = mono.render(into: $0.baseAddress!, frameCount: 1, ratio: call < 64 ? nil : 1.0083, pull: pull) }
            worst = max(worst, abs(Double(output[0]) - sin(2 * .pi * frequency * position / Self.sampleRate)))
        }
        #expect(worst < 1e-4, "Worst error \(worst)")
        #expect(abs(mono.position - (64 + 636 * 1.0083)) < 1e-6)
    }

    /// From 44.1 kHz on the passband is flat to about 18 kHz and falls to about −2.2 dB at 20 kHz, with images of
    /// content below 19.5 kHz at least 80 dB down and of 20 kHz about 55 dB; at 48 kHz, −0.1 dB at 20 kHz.
    @Test(arguments: [
        (44_100.0, 17_000.0, -0.05...0.01, -80.0),
        (44_100, 19_500, -1.3 ... -0.9, -80),
        (44_100, 20_000, -2.5 ... -1.9, -50),
        (48_000, 20_000, -0.2...0.01, -80),
    ])
    func trebleAndImages(sampleRate: Double, frequency: Double, gain: ClosedRange<Double>, image: Double) {
        let measured = Self.measure(frequency, sampleRate: sampleRate, ratio: 1.012 * 1.001)
        #expect(gain.contains(measured.gain), "Gain \(measured.gain) dB")
        #expect(measured.image <= image, "Image \(measured.image) dB")
    }

    /// A mono sine at `frequency` of `sampleRate` resampled at `ratio`: the gain of the tone and the level of its image,
    /// the source's image above Nyquist that resampling folds back next to it, both from one least-squares fit.
    static func measure(_ frequency: Double, sampleRate: Double, ratio: Double) -> (gain: Double, image: Double) {
        let resampler = PCMResampler(channelCount: 1)
        var pulled = 0
        let pull: (UnsafeMutablePointer<Float>, Int) -> Int = { buffer, count in
            for index in 0..<count {
                buffer[index] = Float(sin(2 * .pi * frequency * Double(pulled + index) / sampleRate))
            }
            pulled += count
            return count
        }
        var chunk = [Float](repeating: 0, count: 1024)
        // swiftlint:disable:next force_unwrapping - Non-empty array.
        chunk.withUnsafeMutableBufferPointer { _ = resampler.render(into: $0.baseAddress!, frameCount: 1024, ratio: nil, pull: pull) }
        let start = 2 * .pi * frequency * resampler.position / sampleRate
        var output: [Float] = []
        for _ in 0..<16 {
            // swiftlint:disable:next force_unwrapping - Non-empty array.
            chunk.withUnsafeMutableBufferPointer { _ = resampler.render(into: $0.baseAddress!, frameCount: 1024, ratio: ratio, pull: pull) }
            output += chunk
        }
        let tone = 2 * .pi * frequency * ratio / sampleRate
        let folded = 2 * .pi * (frequency * ratio + sampleRate * (1 - ratio)) / sampleRate
        let basis = output.indices.map { index -> [Double] in
            let time = Double(index)
            return [sin(start + tone * time), cos(start + tone * time), sin(folded * time), cos(folded * time)]
        }
        let fit = leastSquares(basis, Array(output.map(Double.init)))
        return (20 * log10(hypot(fit[0], fit[1])), 20 * log10(hypot(fit[2], fit[3])))
    }

    /// Coefficients of `basis` columns that best fit `values`, by the normal equations.
    static func leastSquares(_ basis: [[Double]], _ values: [Double]) -> [Double] {
        let count = basis[0].count
        var matrix = [[Double]](repeating: [Double](repeating: 0, count: count + 1), count: count)
        for (row, value) in zip(basis, values) {
            for i in 0..<count {
                for j in 0..<count {
                    matrix[i][j] += row[i] * row[j]
                }
                matrix[i][count] += row[i] * value
            }
        }
        for pivot in 0..<count {
            for i in (pivot + 1)..<count {
                let factor = matrix[i][pivot] / matrix[pivot][pivot]
                for j in pivot...count {
                    matrix[i][j] -= factor * matrix[pivot][j]
                }
            }
        }
        var solution = [Double](repeating: 0, count: count)
        for i in stride(from: count - 1, through: 0, by: -1) {
            let known = ((i + 1)..<count).reduce(0) { $0 + matrix[i][$1] * solution[$1] }
            solution[i] = (matrix[i][count] - known) / matrix[i][i]
        }
        return solution
    }
}
