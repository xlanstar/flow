import Accelerate
public import FlowModuleAPI

/// Gated loudness blocks and the sample peak of one media, kept across output formats
/// (docs/architecture/audio.md#loudness-normalization).
///
/// Audio decode thread; a new meter takes it on the control plane while that thread is halted.
// @unchecked: one thread at a time, ordered by the Audio decode thread's halt and join.
@_spi(Benchmark) public final class LoudnessHistory: @unchecked Sendable {
    /// Absolute gate, LUFS (BS.1770-4).
    static let floor = -70.0
    /// 0.1 LU bins up to +10 LUFS; the relative gate falls between bin centers.
    static let binWidth = 0.1
    static let binCount = 800

    private let counts: UnsafeMutablePointer<Int>
    private let energies: UnsafeMutablePointer<Double>
    private var gatedCount = 0
    private var gatedEnergy = 0.0
    /// Largest sample magnitude so far.
    var peak: Float = 0

    public init() {
        counts = .allocate(capacity: Self.binCount)
        counts.initialize(repeating: 0, count: Self.binCount)
        energies = .allocate(capacity: Self.binCount)
        energies.initialize(repeating: 0, count: Self.binCount)
    }

    deinit {
        counts.deallocate()
        energies.deallocate()
    }

    /// Adds a 400 ms block's mean square, summed over channels; blocks below the absolute gate are dropped.
    func add(blockEnergy energy: Double) {
        guard energy > 0 else { return }
        let loudness = Self.loudness(energy)
        guard loudness > Self.floor else { return }
        let bin = min(Int((loudness - Self.floor) / Self.binWidth), Self.binCount - 1)
        counts[bin] += 1
        energies[bin] += energy
        gatedCount += 1
        gatedEnergy += energy
    }

    /// Integrated loudness in LUFS (absolute and −10 LU relative gate), or `nil` before any block passes the gate.
    var integrated: Double? {
        guard gatedCount > 0 else { return nil }
        let relative = Self.loudness(gatedEnergy / Double(gatedCount)) - 10
        // Bins whose center is above the relative gate.
        let first = max(Int(((relative - Self.floor) / Self.binWidth + 0.5).rounded(.down)), 0)
        var count = 0
        var energy = 0.0
        for bin in min(first, Self.binCount)..<Self.binCount {
            count += counts[bin]
            energy += energies[bin]
        }
        guard count > 0 else { return nil }
        return Self.loudness(energy / Double(count))
    }

    @inline(__always)
    static func loudness(_ energy: Double) -> Double { -0.691 + 10 * log10(energy) }
}

/// Measures the PCM the Audio decode thread writes and derives the gain that brings it to the loudness target
/// (docs/architecture/audio.md#loudness-normalization). Allocation-free after `init`.
///
/// Every channel weighs 1: the output has at most two (docs/architecture/audio.md#audio-graph).
// @unchecked: the Audio decode thread's, like the sink that owns it.
@_spi(Benchmark) public final class LoudnessMeter: @unchecked Sendable {
    /// ReplayGain 2.0's reference; EBU R128's −23 LUFS is for broadcast and too quiet for most video.
    static let target = -18.0
    static let maxBoost = 12.0
    /// Sample peak after a boost, dBFS.
    static let ceiling = -1.0

    let history: LoudnessHistory
    private let channels: Int
    private let stepFrames: Int
    private let shelf: Biquad
    private let highPass: Biquad
    /// Per channel: the two delay elements of `shelf`, then of `highPass`.
    private let state: UnsafeMutablePointer<Double>
    /// Weighted sums of squares of the three 100 ms steps before the current one, oldest first, and of the current one.
    private var step0 = 0.0, step1 = 0.0, step2 = 0.0, step = 0.0
    private var completedSteps = 0
    private var stepFramesDone = 0

    public init(format: PCMFormat, history: LoudnessHistory) {
        self.history = history
        channels = format.channelCount
        stepFrames = max(format.sampleRate / 10, 1)
        (shelf, highPass) = Biquad.kWeighting(sampleRate: Double(format.sampleRate))
        state = .allocate(capacity: 4 * channels)
        state.initialize(repeating: 0, count: 4 * channels)
    }

    deinit {
        state.deallocate()
    }

    /// Adds interleaved frames; returns whether a block completed, so `gain` may have changed.
    @discardableResult
    public func measure(_ samples: UnsafeBufferPointer<Float>) -> Bool {
        guard let base = samples.baseAddress else { return false }
        let frames = samples.count / channels
        var peak: Float = 0
        vDSP_maxmgv(base, 1, &peak, vDSP_Length(frames * channels))
        history.peak = max(history.peak, peak)
        var completed = false
        var frame = 0
        while frame < frames {
            let count = min(frames - frame, stepFrames - stepFramesDone)
            if channels == 2 {
                step += weightedSquaresStereo(base + frame * 2, count: count)
            } else {
                for channel in 0..<channels {
                    step += weightedSquares(base + frame * channels + channel, count: count, delay: state + 4 * channel)
                }
            }
            frame += count
            stepFramesDone += count
            if stepFramesDone == stepFrames {
                completeStep()
                completed = completed || completedSteps >= 4
            }
        }
        return completed
    }

    /// Sum of squares of `count` K-weighted samples of one channel, `channels` apart; the filter state stays in registers.
    @inline(__always)
    private func weightedSquares(_ input: UnsafePointer<Float>, count: Int, delay: UnsafeMutablePointer<Double>) -> Double {
        let shelf = shelf
        let highPass = highPass
        var (s1, s2, h1, h2) = (delay[0], delay[1], delay[2], delay[3])
        var sum = 0.0
        var sample = input
        for _ in 0..<count {
            let x = Double(sample.pointee)
            sample += channels
            let shelved = shelf.b0 * x + s1
            s1 = shelf.b1 * x - shelf.a1 * shelved + s2
            s2 = shelf.b2 * x - shelf.a2 * shelved
            let weighted = highPass.b0 * shelved + h1
            h1 = highPass.b1 * shelved - highPass.a1 * weighted + h2
            h2 = highPass.b2 * shelved - highPass.a2 * weighted
            sum += weighted * weighted
        }
        (delay[0], delay[1], delay[2], delay[3]) = (s1, s2, h1, h2)
        return sum
    }

    /// `weightedSquares` of both channels of interleaved stereo at once, one per SIMD lane: each filter is a serial
    /// recurrence, so two independent channels fill the pipeline that one leaves idle (1.7× on an M4 Max). Each lane
    /// does `weightedSquares`'s arithmetic.
    @inline(__always)
    private func weightedSquaresStereo(_ input: UnsafePointer<Float>, count: Int) -> Double {
        let shelf = shelf
        let highPass = highPass
        // `state` holds each channel's four delays in a row; lanes are channels.
        var s1 = SIMD2(state[0], state[4]), s2 = SIMD2(state[1], state[5])
        var h1 = SIMD2(state[2], state[6]), h2 = SIMD2(state[3], state[7])
        var sum = SIMD2<Double>()
        var sample = input
        for _ in 0..<count {
            let x = SIMD2(Double(sample[0]), Double(sample[1]))
            sample += 2
            let shelved = shelf.b0 * x + s1
            s1 = shelf.b1 * x - shelf.a1 * shelved + s2
            s2 = shelf.b2 * x - shelf.a2 * shelved
            let weighted = highPass.b0 * shelved + h1
            h1 = highPass.b1 * shelved - highPass.a1 * weighted + h2
            h2 = highPass.b2 * shelved - highPass.a2 * weighted
            sum += weighted * weighted
        }
        (state[0], state[1], state[2], state[3]) = (s1[0], s2[0], h1[0], h2[0])
        (state[4], state[5], state[6], state[7]) = (s1[1], s2[1], h1[1], h2[1])
        return sum[0] + sum[1]
    }

    /// Linear gain to the target, or `nil` until a block passes the gate.
    public var gain: Float? {
        history.integrated.map { Self.gain(integrated: $0, peak: history.peak) }
    }

    /// `target − integrated`, at most `maxBoost`; a boost stays within the peak's headroom to `ceiling`, but the peak
    /// never lowers the gain below 1.
    static func gain(integrated: Double, peak: Float) -> Float {
        var decibels = min(target - integrated, maxBoost)
        if decibels > 0, peak > 0 {
            decibels = min(decibels, max(ceiling - 20 * log10(Double(peak)), 0))
        }
        return Float(pow(10, decibels / 20))
    }

    private func completeStep() {
        completedSteps += 1
        if completedSteps >= 4 {
            // 400 ms blocks overlapping by 75%: mean square of the last four steps.
            history.add(blockEnergy: (step0 + step1 + step2 + step) / Double(4 * stepFrames))
        }
        (step0, step1, step2, step) = (step1, step2, step, 0)
        stepFramesDone = 0
    }
}

/// One second-order section, run in transposed direct form II in `Double`: the 38 Hz high-pass would lose precision in
/// `Float`.
struct Biquad: Equatable {
    var b0: Double, b1: Double, b2: Double, a1: Double, a2: Double

    /// BS.1770-4's K-weighting (high shelf, then RLB high-pass), designed for `sampleRate` from the analog prototypes
    /// whose bilinear transform at 48 kHz gives the standard's coefficients.
    static func kWeighting(sampleRate: Double) -> (shelf: Biquad, highPass: Biquad) {
        // Prewarped frequency `kk` and quality `qq` of each analog prototype.
        var kk = tan(Double.pi * 1681.974450955533 / sampleRate)
        var qq = 0.7071752369554196
        let vh = pow(10, 3.999843853973347 / 20)
        let vb = pow(vh, 0.4996667741545416)
        var a0 = 1 + kk / qq + kk * kk
        let shelf = Biquad(
            b0: (vh + vb * kk / qq + kk * kk) / a0,
            b1: 2 * (kk * kk - vh) / a0,
            b2: (vh - vb * kk / qq + kk * kk) / a0,
            a1: 2 * (kk * kk - 1) / a0,
            a2: (1 - kk / qq + kk * kk) / a0
        )
        kk = tan(Double.pi * 38.13547087602444 / sampleRate)
        qq = 0.5003270373238773
        a0 = 1 + kk / qq + kk * kk
        let highPass = Biquad(b0: 1, b1: -2, b2: 1, a1: 2 * (kk * kk - 1) / a0, a2: (1 - kk / qq + kk * kk) / a0)
        return (shelf, highPass)
    }
}
