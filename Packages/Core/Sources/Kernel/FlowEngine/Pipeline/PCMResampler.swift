import Darwin

/// Plays interleaved PCM up to ±`maximumDeviation` faster or slower by resampling, for the Audio render thread (hard
/// real-time): a polyphase windowed-sinc filter of `taps` taps over `phases` phases, linearly interpolated between them.
///
/// Without a ratio it passes the source straight through. Given one, it enters by pulling `lookAheadFrames` once and
/// continues at the next frame; given none again, it slews its phase onto a whole frame by at most `leaveDeviation`, plays
/// the look-ahead, and returns to direct. A fault returns at once, at the nearest whole frame. No source frame is lost or
/// repeated. The filter is symmetric: `position` is where the next output frame is heard in the source.
///
/// The table and buffers are allocated in `init`, and output renders in chunks of `chunkFrames`, so any frame count works
/// without allocation, locks, or system calls.
@_spi(Benchmark) public final class PCMResampler {
    /// Source frames per output frame beyond 1 ± this fault to direct: the 1.2% video speed band compounded with the
    /// clock's 0.05% catch-up slew and 0.1% drift, rounded up.
    static let maximumDeviation = 0.0136
    /// Ratio deviation while slewing onto a whole frame to leave: under 2 cents, at most 500 output frames.
    static let leaveDeviation = 0.001
    static let taps = 32
    static let phases = 256
    /// Kaiser window: about 80 dB stopband; measured to keep a 1 kHz sine 93 dB above noise and distortion.
    static let kaiserBeta = 8.0
    /// Of the source's Nyquist frequency. At 44.1 kHz: flat to about 18 kHz, −2.2 dB at 20 kHz; images of content below
    /// 19.5 kHz 80 dB down, of 20 kHz 55 dB. At 48 kHz: −0.1 dB at 20 kHz, images 80 dB down.
    static let cutoff = 0.95
    /// Output frames per filter pass.
    static let chunkFrames = 512
    /// Source frames before `position` the filter reads.
    static let historyFrames = taps / 2 - 1
    /// Source frames from `position` on the filter reads: pulled ahead of a direct pass when entering.
    static let lookAheadFrames = taps / 2 + 1
    /// One source frame in fixed point: positions are exact, so the same however output is split into calls.
    static let one: Int64 = 1 << 32
    /// The fraction's top 8 bits pick the phase; the rest interpolate.
    static let phaseShift: Int64 = 24

    private enum Mode {
        case direct
        case resampling
        /// Playing the pulled frames from `position` on, then direct.
        case draining
    }

    /// What one `render` did.
    public struct Rendered: Equatable {
        /// Output frames from the source; silence follows them if the source ran dry while direct.
        let filled: Int
        /// The ratio was outside the band, or the source ran dry while resampling: direct from then on.
        let faulted: Bool
    }

    let channelCount: Int
    /// Source frames one chunk can span, per channel of `window`.
    private let windowFrames: Int
    /// `leaveDeviation` in fixed point.
    private let leaveStep = Int64(leaveDeviation * Double(one))
    /// `phases` rows of `taps` coefficients then `taps` slopes to the next row; `sharedTable`.
    private let table: UnsafeMutablePointer<Float>
    /// Planar source frames from `windowStart`.
    private let window: UnsafeMutablePointer<Float>
    /// Interleaved frames of one pull.
    private let staging: UnsafeMutablePointer<Float>
    /// Four partial sums per output sample of one chunk.
    private let sums: UnsafeMutablePointer<SIMD4<Float>>
    private var mode = Mode.direct
    private var windowStart = -historyFrames
    /// Source frame of the next output frame since the last `flush`, and its fraction in units of `1 / one`.
    private(set) var frame = 0
    private var fraction: Int64 = 0
    /// Source frames pulled since the last `flush`.
    private(set) var pulledFrames = 0

    public init(channelCount: Int) {
        self.channelCount = channelCount
        windowFrames = Self.taps + Self.chunkFrames + Int((Double(Self.chunkFrames) * Self.maximumDeviation).rounded(.up)) + 1
        table = Self.sharedTable
        window = .allocate(capacity: channelCount * windowFrames)
        window.initialize(repeating: 0, count: channelCount * windowFrames)
        staging = .allocate(capacity: channelCount * windowFrames)
        staging.initialize(repeating: 0, count: channelCount * windowFrames)
        sums = .allocate(capacity: channelCount * Self.chunkFrames)
        sums.initialize(repeating: .zero, count: channelCount * Self.chunkFrames)
    }

    deinit {
        window.deallocate()
        staging.deallocate()
        sums.deallocate()
    }

    var isDirect: Bool { mode == .direct }

    /// Where the next output frame is heard, in source frames since the last `flush`.
    var position: Double { Double(frame) + Double(fraction) / Double(Self.one) }

    /// Drops the pulled frames and the history; positions count from 0 again.
    func flush() {
        mode = .direct
        frame = 0
        fraction = 0
        pulledFrames = 0
        windowStart = -Self.historyFrames
        for channel in 0..<channelCount {
            (window + channel * windowFrames).update(repeating: 0, count: Self.historyFrames)
        }
    }

    /// Leaves at once: plays the pulled frames from the nearest whole frame, then direct.
    func fault() {
        guard mode == .resampling else { return }
        if fraction >= Self.one / 2 { frame = min(frame + 1, pulledFrames) }
        fraction = 0
        mode = .draining
    }

    /// Renders `frameCount` interleaved frames into `output`. `ratio` is source frames per output frame; `nil` leaves.
    /// `pull` writes up to the given count of interleaved source frames and returns how many it wrote.
    public func render(
        into output: UnsafeMutablePointer<Float>, frameCount: Int, ratio: Double?, pull: (UnsafeMutablePointer<Float>, Int) -> Int
    ) -> Rendered {
        var delta: Int64?
        var faulted = false
        if let ratio {
            // Also catches NaN.
            if abs(ratio - 1) <= Self.maximumDeviation {
                delta = Int64(((ratio - 1) * Double(Self.one)).rounded())
            } else {
                fault()
                faulted = true
            }
        }
        var done = 0
        while done < frameCount {
            let destination = output + done * channelCount
            switch mode {
            case .direct:
                if delta != nil {
                    if !enter(pull) {
                        delta = nil
                        faulted = true
                    }
                    continue
                }
                let count = pull(destination, frameCount - done)
                appendHistory(destination, frames: count)
                done += count
                if done < frameCount {
                    (destination + count * channelCount).update(repeating: 0, count: (frameCount - done) * channelCount)
                    return Rendered(filled: done, faulted: faulted)
                }
            case .draining:
                done += drain(into: destination, frames: frameCount - done)
            case .resampling:
                guard let count = resample(into: destination, frames: frameCount - done, delta: delta, pull: pull) else {
                    fault()
                    delta = nil
                    faulted = true
                    continue
                }
                done += count
            }
        }
        return Rendered(filled: frameCount, faulted: faulted)
    }

    /// Pulls the look-ahead after the history; `false`, draining what came, if the source ran dry.
    private func enter(_ pull: (UnsafeMutablePointer<Float>, Int) -> Int) -> Bool {
        guard fill(upTo: frame + Self.lookAheadFrames, from: pull) else {
            mode = .draining
            return false
        }
        mode = .resampling
        return true
    }

    /// Up to one chunk, `delta` beyond one source frame per output frame, or slewing onto a whole frame without it, then
    /// draining once on it. Returns the output frame count, or `nil` if the source ran dry.
    private func resample(
        into output: UnsafeMutablePointer<Float>, frames: Int, delta: Int64?, pull: (UnsafeMutablePointer<Float>, Int) -> Int
    ) -> Int? {
        var count = min(frames, Self.chunkFrames)
        let step: Int64
        var end: (frame: Int, fraction: Int64)
        if let delta {
            step = delta
            end = advance(frames: count, delta: step)
        } else {
            guard fraction != 0 else {
                mode = .draining
                return 0
            }
            let target = fraction < Self.one / 2 ? 0 : Self.one
            let slewFrames = (abs(target - fraction) + leaveStep - 1) / leaveStep
            step = (target - fraction) / slewFrames
            if slewFrames <= count {
                count = Int(slewFrames)
                end = (frame + count + Int(target / Self.one), 0)
            } else {
                end = advance(frames: count, delta: step)
            }
        }
        shiftWindow()
        guard fill(upTo: end.frame + Self.lookAheadFrames, from: pull) else { return nil }
        filter(into: output, frames: count, delta: step)
        (frame, fraction) = end
        return count
    }

    /// The position `frames` output frames on.
    @inline(__always)
    private func advance(frames: Int, delta: Int64) -> (frame: Int, fraction: Int64) {
        let offset = fraction + Int64(frames) * delta
        return (frame + frames + Int(offset >> 32), offset & (Self.one - 1))
    }

    /// Output frame `m` of the chunk is heard `fraction + m × delta` after source frame `frame + m`; the window starts
    /// `historyFrames` before `frame`.
    @inline(__always)
    private func filter(into output: UnsafeMutablePointer<Float>, frames: Int, delta: Int64) {
        // Stereo as a constant, so its channel loop unrolls.
        if channelCount == 2 {
            filter(into: output, frames: frames, delta: delta, channels: 2)
        } else {
            filter(into: output, frames: frames, delta: delta, channels: channelCount)
        }
    }

    @inline(__always)
    private func filter(into output: UnsafeMutablePointer<Float>, frames: Int, delta: Int64, channels: Int) {
        let windowFrames = windowFrames
        let window = window
        let sums = sums
        let table = UnsafeRawPointer(table)
        let rowBytes = 2 * Self.taps * MemoryLayout<Float>.stride
        let slopes = Self.taps * MemoryLayout<Float>.stride
        let weightMask = (Int64(1) << Self.phaseShift) - 1
        let weightScale = 1 / Float(Int64(1) << Self.phaseShift)
        var offset = fraction
        for index in 0..<frames {
            let bits = offset & (Self.one - 1)
            let row = table + Int(truncatingIfNeeded: bits >> Self.phaseShift) &* rowBytes
            let weight = SIMD4<Float>(repeating: Float(bits & weightMask) * weightScale)
            let taps = (
                Self.tap(row, 0, slopes, weight), Self.tap(row, 16, slopes, weight), Self.tap(row, 32, slopes, weight),
                Self.tap(row, 48, slopes, weight), Self.tap(row, 64, slopes, weight), Self.tap(row, 80, slopes, weight),
                Self.tap(row, 96, slopes, weight), Self.tap(row, 112, slopes, weight)
            )
            let start = index &+ Int(truncatingIfNeeded: offset >> 32)
            for channel in 0..<channels {
                let source = UnsafeRawPointer(window + (channel &* windowFrames &+ start))
                var even = taps.0 * source.loadUnaligned(as: SIMD4<Float>.self)
                var odd = taps.1 * source.loadUnaligned(fromByteOffset: 16, as: SIMD4<Float>.self)
                even.addProduct(taps.2, source.loadUnaligned(fromByteOffset: 32, as: SIMD4<Float>.self))
                odd.addProduct(taps.3, source.loadUnaligned(fromByteOffset: 48, as: SIMD4<Float>.self))
                even.addProduct(taps.4, source.loadUnaligned(fromByteOffset: 64, as: SIMD4<Float>.self))
                odd.addProduct(taps.5, source.loadUnaligned(fromByteOffset: 80, as: SIMD4<Float>.self))
                even.addProduct(taps.6, source.loadUnaligned(fromByteOffset: 96, as: SIMD4<Float>.self))
                odd.addProduct(taps.7, source.loadUnaligned(fromByteOffset: 112, as: SIMD4<Float>.self))
                sums[index &* channels &+ channel] = even + odd
            }
            offset &+= delta
        }
        // Summed lanes in a separate pass: a sum in the loop above makes LLVM split its vectors in halves.
        let lanes = UnsafeRawPointer(sums).assumingMemoryBound(to: Float.self)
        for sample in 0..<(frames &* channels) {
            let lane = sample &* 4
            output[sample] = (lanes[lane] + lanes[lane &+ 1]) + (lanes[lane &+ 2] + lanes[lane &+ 3])
        }
    }

    /// Four taps at `byteOffset` of `row`, interpolated toward the next row by `weight`.
    @inline(__always)
    private static func tap(_ row: UnsafeRawPointer, _ byteOffset: Int, _ slopes: Int, _ weight: SIMD4<Float>) -> SIMD4<Float> {
        row.loadUnaligned(fromByteOffset: byteOffset, as: SIMD4<Float>.self)
            .addingProduct(weight, row.loadUnaligned(fromByteOffset: slopes + byteOffset, as: SIMD4<Float>.self))
    }

    /// Plays pulled frames from `position` on, then returns to direct; returns the count.
    private func drain(into output: UnsafeMutablePointer<Float>, frames: Int) -> Int {
        let count = min(pulledFrames - frame, frames)
        let first = frame - windowStart
        for channel in 0..<channelCount {
            let source = window + channel * windowFrames + first
            for index in 0..<count {
                output[index &* channelCount &+ channel] = source[index]
            }
        }
        frame += count
        if frame == pulledFrames {
            shiftWindow()
            mode = .direct
        }
        return count
    }

    /// Moves the window to start `historyFrames` before `frame`.
    private func shiftWindow() {
        let shift = frame - Self.historyFrames - windowStart
        guard shift > 0 else { return }
        let kept = pulledFrames - windowStart - shift
        for channel in 0..<channelCount {
            let plane = window + channel * windowFrames
            plane.update(from: plane + shift, count: kept)
        }
        windowStart += shift
    }

    /// Pulls source frames into the window until `end`; `false` if the source ran dry.
    private func fill(upTo end: Int, from pull: (UnsafeMutablePointer<Float>, Int) -> Int) -> Bool {
        let wanted = end - pulledFrames
        guard wanted > 0 else { return true }
        let count = pull(staging, wanted)
        let planes = window + (pulledFrames - windowStart)
        // Stereo on its own: frame by frame, the loop vectorizes as `ld2`.
        if channelCount == 2 {
            for index in 0..<count {
                planes[index] = staging[index &* 2]
                planes[windowFrames &+ index] = staging[index &* 2 &+ 1]
            }
        } else {
            for channel in 0..<channelCount {
                let plane = planes + channel &* windowFrames
                for index in 0..<count {
                    plane[index] = staging[index &* channelCount &+ channel]
                }
            }
        }
        pulledFrames += count
        return count == wanted
    }

    /// Keeps the last `historyFrames` of `frames` frames played direct from `source`.
    private func appendHistory(_ source: UnsafeMutablePointer<Float>, frames: Int) {
        let history = Self.historyFrames
        let kept = max(history - frames, 0)
        let added = history - kept
        for channel in 0..<channelCount {
            let plane = window + channel * windowFrames
            plane.update(from: plane + (history - kept), count: kept)
            for index in 0..<added {
                plane[kept + index] = source[(frames - added + index) &* channelCount &+ channel]
            }
        }
        frame += frames
        pulledFrames += frames
        windowStart = frame - history
    }
}

// MARK: Filter table

extension PCMResampler {
    /// Every resampler reads one copy; made on first use, on the control plane, and never freed.
    // nonisolated(unsafe): written only while being made, then read only.
    private nonisolated(unsafe) static let sharedTable: UnsafeMutablePointer<Float> = {
        let table = UnsafeMutablePointer<Float>.allocate(capacity: phases * 2 * taps)
        fillTable(table)
        return table
    }()

    /// Row `p` holds the taps for a fraction of `p / phases`, each normalized to unity gain at DC.
    private static func fillTable(_ table: UnsafeMutablePointer<Float>) {
        let half = Double(taps / 2)
        let normalization = besselI0(kaiserBeta)
        var row = [Double](repeating: 0, count: taps)
        var next = [Double](repeating: 0, count: taps)
        func fill(at fraction: Double, into values: inout [Double]) {
            for index in 0..<taps {
                let time = Double(index - historyFrames) - fraction
                let edge = time / half
                let window = besselI0(kaiserBeta * max(1 - edge * edge, 0).squareRoot()) / normalization
                let argument = Double.pi * cutoff * time
                values[index] = window * (argument == 0 ? 1 : sin(argument) / argument)
            }
            let sum = values.reduce(0, +)
            for index in 0..<taps {
                values[index] /= sum
            }
        }
        fill(at: 0, into: &row)
        for phase in 0..<phases {
            fill(at: Double(phase + 1) / Double(phases), into: &next)
            let coefficients = table + phase * 2 * taps
            for index in 0..<taps {
                coefficients[index] = Float(row[index])
                coefficients[taps + index] = Float(next[index] - row[index])
            }
            swap(&row, &next)
        }
    }

    /// Modified Bessel function of the first kind, order 0.
    private static func besselI0(_ value: Double) -> Double {
        var sum = 1.0
        var term = 1.0
        var order = 1.0
        while term > sum * 1e-17 {
            term *= (value / (2 * order)) * (value / (2 * order))
            sum += term
            order += 1
        }
        return sum
    }
}
