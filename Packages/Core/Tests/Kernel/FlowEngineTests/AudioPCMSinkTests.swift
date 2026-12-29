@_spi(Benchmark) @testable import FlowEngine
import FlowMedia
import FlowModuleAPI
import Foundation
import Synchronization
import Testing

/// `AudioPCMSink` keeps what it writes into the PCM ring within full scale (docs/architecture/audio.md#audio-graph).
struct AudioPCMSinkTests {
    static let format = PCMFormat(sampleRate: 48_000, channelCount: 2)
    let shared = PlaybackAtomics(statistics: PlaybackStatistics())
    let pcm = PCMBuffer(format: Self.format, capacityFrames: 1 << 17, lowWaterFrames: 0, producerWakeup: Wakeup())
    let sink: AudioPCMSink

    init() {
        sink = AudioPCMSink(pcm: pcm, shared: shared, loudness: LoudnessHistory())
        sink.generation = 1
    }

    /// Stereo sine of `seconds` at `amplitude`; the right channel at half of it, to catch a gain that mixes channels.
    static func sine(_ amplitude: Float, seconds: Double) -> [Float] {
        (0..<Int(seconds * 48_000)).flatMap { frame in
            let value = amplitude * Float(sin(2 * .pi * 997 * Double(frame) / 48_000))
            return [value, value / 2]
        }
    }

    /// Writes `samples` in packets of 1024 frames, as a decoder does, and returns what reached the ring.
    func write(_ samples: [Float]) -> [Float] {
        samples.withUnsafeBufferPointer { buffer in
            for start in stride(from: 0, to: buffer.count, by: 2048) {
                sink.write(UnsafeBufferPointer(rebasing: buffer[start..<min(start + 2048, buffer.count)]), pts: nil)
            }
        }
        _ = pcm.segment()
        var written = [Float](repeating: .nan, count: pcm.bufferedFrames * 2)
        written.withUnsafeMutableBufferPointer { buffer in
            // swiftlint:disable:next force_unwrapping - Non-empty array.
            pcm.read(into: buffer.baseAddress!, frames: buffer.count / 2)
        }
        return written
    }

    @Test func samplesWithinFullScalePassUntouched() {
        let samples = Self.sine(1, seconds: 0.5)
        #expect(write(samples) == samples)
    }

    /// A 5.1 downmix's worst case: the limited samples stay within full scale and keep the loud part loud.
    @Test func overloadStaysWithinFullScale() {
        let written = write(Self.sine(2.41, seconds: 0.5))
        #expect(written.count == 48_000)
        #expect(written.allSatisfy { abs($0) <= 1 })
        #expect(written.map(abs).max() ?? 0 > 0.99)
        let left = stride(from: 0, to: written.count, by: 2).map { written[$0] }
        let right = stride(from: 1, to: written.count, by: 2).map { written[$0] }
        #expect(zip(left, right).allSatisfy { abs($0 / 2 - $1) < 1e-6 }, "Both channels take the same gain")
    }

    /// The gain falls from unity within the attack; samples on the way are clipped.
    @Test func overloadAfterQuietAudioStaysWithinFullScale() {
        let quiet = Self.sine(0.5, seconds: 0.1)
        let written = write(quiet + Self.sine(2.41, seconds: 0.1))
        #expect(Array(written[0..<8192]) == Array(quiet[0..<8192]), "Unity before the overload's packet")
        #expect(written.allSatisfy { abs($0) <= 1 })
    }

    @Test func gainReturnsToUnityAfterTheOverload() {
        let quiet = Self.sine(0.5, seconds: 1.5)
        let written = write(Self.sine(2.41, seconds: 0.1) + quiet)
        let tail = Array(written.suffix(4800))
        #expect(written.allSatisfy { abs($0) <= 1 })
        #expect(tail == Array(quiet.suffix(4800)), "Unity gain within 1.5 s")
        #expect(written[9600..<10_000] != quiet[0..<400], "Still limited just after the overload")
    }

    /// A corrupt packet's sample does not mute what follows: the gain stays at least −12 dB and recovers within 1 s.
    @Test(arguments: [Float.infinity, 1000, .nan])
    func outlierRecoversWithinOneSecond(_ outlier: Float) {
        var spike = Self.sine(0.5, seconds: 1024.0 / 48_000)
        spike[100] = outlier
        let quiet = Self.sine(0.5, seconds: 1.1)
        let written = Array(write(spike + quiet).dropFirst(spike.count))
        let finite = written.allSatisfy(\.isFinite)
        #expect(finite)
        // At −12 dB or more right after it.
        let after = written.prefix(2048).map(abs).max() ?? 0
        #expect(after > 0.5 * 0.249, "Not muted after it: \(after)")
        #expect(Array(written.suffix(4800)) == Array(quiet.suffix(4800)), "Unity gain within 1.1 s")
    }

    @Test func newGenerationStartsAtUnityGain() {
        _ = write(Self.sine(2.41, seconds: 0.1))
        sink.generation = 2
        let quiet = Self.sine(0.5, seconds: 0.1)
        #expect(write(quiet) == quiet)
    }

    /// Normalization measures the limited samples, so its peak headroom holds for what plays.
    @Test func loudnessMeasuresTheLimitedPeak() {
        shared.normalizing.store(true, ordering: .relaxed)
        _ = write(Self.sine(2.41, seconds: 0.5))
        #expect(sink.loudness.peak <= 1)
        #expect(sink.loudness.peak > 0.99)
    }
}
