@_spi(Benchmark) @testable import FlowEngine
import FlowModuleAPI
import Foundation
import Testing

/// BS.1770-4 measurement and the normalization gain (docs/architecture/audio.md#loudness-normalization).
struct LoudnessMeterTests {
    /// Interleaved sine of `seconds` at `dBFS` peak on every channel.
    static func sine(_ dBFS: Double, seconds: Double, rate: Int = 48_000, channels: Int = 2, frequency: Double = 997) -> [Float] {
        let amplitude = pow(10, dBFS / 20)
        return (0..<Int(seconds * Double(rate))).flatMap { frame in
            let value = Float(amplitude * sin(2 * .pi * frequency * Double(frame) / Double(rate)))
            return Array(repeating: value, count: channels)
        }
    }

    /// Feeds `samples` in packets of 1024 frames, as a decoder writes them.
    static func measure(_ samples: [Float], format: PCMFormat, history: LoudnessHistory = LoudnessHistory()) -> LoudnessMeter {
        let meter = LoudnessMeter(format: format, history: history)
        samples.withUnsafeBufferPointer { buffer in
            let packet = 1024 * format.channelCount
            for start in stride(from: 0, to: buffer.count, by: packet) {
                meter.measure(UnsafeBufferPointer(rebasing: buffer[start..<min(start + packet, buffer.count)]))
            }
        }
        return meter
    }

    @Test func kWeightingMatchesTheStandardAt48kHz() {
        let (shelf, highPass) = Biquad.kWeighting(sampleRate: 48_000)
        // ITU-R BS.1770-4, tables 1 and 2.
        let expected = [
            (shelf.b0, 1.53512485958697), (shelf.b1, -2.69169618940638), (shelf.b2, 1.19839281085285),
            (shelf.a1, -1.69065929318241), (shelf.a2, 0.73248077421585),
            (highPass.b0, 1), (highPass.b1, -2), (highPass.b2, 1),
            (highPass.a1, -1.99004745483398), (highPass.a2, 0.99007225036621),
        ]
        for (actual, standard) in expected {
            #expect(abs(actual - standard) < 1e-8)
        }
    }

    /// EBU Tech 3341: a 997 Hz sine at −20 dBFS on both channels measures −20 LUFS; on one channel 3 dB less.
    @Test(arguments: [(48_000, 2, -20.0), (44_100, 2, -20.0), (96_000, 2, -20.0), (48_000, 1, -23.01)])
    func sineMeasuresItsLevel(rate: Int, channels: Int, expected: Double) throws {
        let format = PCMFormat(sampleRate: rate, channelCount: channels)
        let meter = Self.measure(Self.sine(-20, seconds: 5, rate: rate, channels: channels), format: format)
        let loudness = try #require(meter.history.integrated)
        #expect(abs(loudness - expected) < 0.1, "Measured \(loudness) LUFS")
    }

    /// EBU Tech 3341 case 3 (shortened): quiet passages under the relative gate do not lower the result.
    @Test func relativeGateDropsQuietPassages() throws {
        let format = PCMFormat(sampleRate: 48_000, channelCount: 2)
        let samples = Self.sine(-36, seconds: 5) + Self.sine(-23, seconds: 20) + Self.sine(-36, seconds: 5)
        let loudness = try #require(Self.measure(samples, format: format).history.integrated)
        #expect(abs(loudness - -23) < 0.1, "Measured \(loudness) LUFS")
    }

    @Test func silenceHasNoLoudness() {
        let format = PCMFormat(sampleRate: 48_000, channelCount: 2)
        let meter = Self.measure(Array(repeating: 0, count: 48_000 * 2), format: format)
        #expect(meter.history.integrated == nil)
        #expect(meter.gain == nil)
    }

    @Test func blocksCompleteEvery100msAfterTheFirst400ms() {
        let format = PCMFormat(sampleRate: 48_000, channelCount: 2)
        let meter = LoudnessMeter(format: format, history: LoudnessHistory())
        let step = Self.sine(-20, seconds: 0.1)
        let completed = (0..<6).map { _ in step.withUnsafeBufferPointer { meter.measure($0) } }
        #expect(completed == [false, false, false, true, true, true])
    }

    /// A meter for another output format continues the media's history.
    @Test func historyCarriesAcrossFormats() throws {
        let history = LoudnessHistory()
        _ = Self.measure(Self.sine(-20, seconds: 3), format: PCMFormat(sampleRate: 48_000, channelCount: 2), history: history)
        let meter = Self.measure(
            Self.sine(-20, seconds: 3, rate: 44_100),
            format: PCMFormat(sampleRate: 44_100, channelCount: 2),
            history: history
        )
        #expect(try abs(#require(meter.history.integrated) - -20) < 0.1)
        #expect(abs(history.peak - 0.1) < 0.001)
    }

    @Test(arguments: [
        // Loud: cut to the target.
        (-8.0, Float(0.9), -10.0),
        // Quiet with headroom: boosted to the target.
        (-28.0, Float(0.1), 10.0),
        // At most +12 dB.
        (-40.0, Float(0.01), 12.0),
        // A boost stops 1 dB under full scale.
        (-28.0, Float(0.5), 20 * log10(0.5) * -1 - 1),
        // Peaks at full scale: no boost, but no cut either.
        (-24.0, Float(1), 0.0),
        (-24.0, Float(1.2), 0.0),
    ])
    func gainBringsLoudnessToTheTarget(integrated: Double, peak: Float, decibels: Double) {
        let gain = LoudnessMeter.gain(integrated: integrated, peak: peak)
        #expect(abs(20 * log10(Double(gain)) - decibels) < 0.001)
    }
}
