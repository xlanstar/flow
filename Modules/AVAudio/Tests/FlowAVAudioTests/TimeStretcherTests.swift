@testable import FlowAVAudio
import AudioToolbox
import AVFAudio
import FlowMedia
import FlowModuleAPI
import Synchronization
import Testing

/// Writes each frame's index to every channel, so output shows which source frame plays; records each pull.
final class RampSource: AudioRenderSource {
    struct Pull {
        var timestamp: AudioTimestamp
        var frames: Int
    }

    let pulls = Mutex<[Pull]>([])
    private let next = Atomic<Int>(0)

    func render(into buffer: UnsafeMutablePointer<Float>, frameCount: Int, timestamp: AudioTimestamp) -> Bool {
        let first = next.add(frameCount, ordering: .relaxed).oldValue
        for frame in 0..<frameCount {
            buffer[2 * frame] = Float(first + frame)
            buffer[2 * frame + 1] = Float(first + frame)
        }
        pulls.withLock { $0.append(Pull(timestamp: timestamp, frames: frameCount)) }
        return true
    }

    func outputFormatDidChange() {}
}

/// Offline, through the real output: the stretcher's own unit renders as on a device.
@Suite(.serialized)
struct TimeStretcherTests {
    static let blockFrames: AVAudioFrameCount = 512
    static let format = PCMFormat(sampleRate: 48_000, channelCount: 2)

    func makeOutput() throws -> (AVAudioEngineOutput, RampSource) {
        let source = RampSource()
        let output = try AVAudioEngineOutput(source: source, preferred: Self.format, manualRenderingFrames: Self.blockFrames)
        return (output, source)
    }

    /// Renders `blocks` blocks and returns the left channel.
    func render(_ output: AVAudioEngineOutput, blocks: Int) throws -> [Float] {
        let engine = output.engine
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: Self.blockFrames))
        var samples: [Float] = []
        for _ in 0..<blocks {
            #expect(try engine.renderOffline(Self.blockFrames, to: buffer) == .success)
            let data = try #require(buffer.floatChannelData)[0]
            samples += (0..<Int(buffer.frameLength)).map { data[2 * $0] }
        }
        return samples
    }

    /// Length of the run of consecutive frame indices that ends at `end`.
    func consecutiveRun(_ samples: [Float], endingAt end: Int) -> Int {
        var index = end
        while index > 0, samples[index - 1] + 1 == samples[index] { index -= 1 }
        return end - index + 1
    }

    @Test func latencyModelMatchesTheUnit() throws {
        let slot = try #require(AudioRenderSlots.acquire())
        defer { AudioRenderSlots.release(slot) }
        let state = try AudioRenderState(source: RampSource(), format: Self.format, slot: slot)
        #expect(state.stretch.stretcher.delay > 0)
        for rate in [0.25, 0.5, 0.75, 1, 1.25, 1.5, 2, 3, 4] {
            let model = state.stretch.stretcher.latency(rate: rate)
            let reported = state.stretch.stretcher.reportedLatency(rate: rate, sampleRate: Self.format.sampleRate)
            #expect(abs(model - reported) < 0.5, "Rate \(rate): model \(model), unit \(reported)")
        }
        #expect(abs(state.stretch.stretcher.latency(rate: 1) - Double(state.stretch.stretcher.delay)) < 0.5)
    }

    /// Direct, the stretcher holds no audio; stretching, a flush drops its delay and returns to direct.
    @Test func flushReturnsTheDroppedFrames() throws {
        let slot = try #require(AudioRenderSlots.acquire())
        defer { AudioRenderSlots.release(slot) }
        let state = try AudioRenderState(source: RampSource(), format: Self.format, slot: slot)
        AudioRenderSlots.bind(state)
        #expect(state.stretch.flush() == 0)
        state.stretch.enter(at: 0)
        #expect(!state.stretch.isDirect)
        #expect(state.stretch.flush() == state.stretch.stretcher.delay)
        #expect(state.stretch.isDirect)
    }

    /// 1 → 0.5 → 1: output continues at the next source frame on entering, and after leaving every frame plays once, in
    /// order; the source's sample time never jumps, so the clock is not re-anchored.
    @Test func enteringAndLeavingIsSeamless() throws {
        let (output, source) = try makeOutput()
        try output.start()
        var samples = try render(output, blocks: 20)
        let entered = samples.count
        output.setRate(0.5)
        samples += try render(output, blocks: 40)
        // Stretched from the first frame, so not exact, but no gap or jump: the pre-roll lines the unit up.
        let steps = (entered..<(entered + 256)).map { samples[$0] - samples[$0 - 1] }
        #expect(steps.allSatisfy { $0 > 0 && $0 < 3 }, "Continues at the next frame: \(steps.prefix(16))")

        output.setRate(1)
        samples += try render(output, blocks: 60)
        let delay = 4096
        // Settling, draining, and pulling straight again play as one run.
        let tail = consecutiveRun(samples, endingAt: samples.count - 1)
        #expect(tail >= 3 * delay, "Run of \(tail) frames")
        let pulls = source.pulls.withLock { $0 }
        #expect(Float(pulls.last.map { Int($0.timestamp.sampleTime) + $0.frames - 1 } ?? 0) == samples.last, "Plays straight from the source")
        for (previous, pull) in zip(pulls, pulls.dropFirst()) {
            #expect(pull.timestamp.sampleTime == previous.timestamp.sampleTime + Int64(previous.frames))
        }
        #expect(pulls.last?.timestamp.latency == 0, "No stretch latency once straight")
    }

    /// Each pull reports when its first frame is heard: pre-roll frames at rate 1 from the output position, stretched
    /// ones after the unit's latency.
    @Test func pullsReportWhenTheyAreHeard() throws {
        let (output, source) = try makeOutput()
        try output.start()
        _ = try render(output, blocks: 4)
        let before = source.pulls.withLock { $0.count }
        output.setRate(2)
        _ = try render(output, blocks: 4)
        let pulls = source.pulls.withLock { Array($0.dropFirst(before)) }
        let nanoseconds = { (frames: Double) in Int64(frames * 1e9 / 48_000) }
        let preroll = try #require(pulls.first)
        #expect(preroll.timestamp.latency == 0, "First pre-roll frame plays at the start of the buffer")
        let stretched = try #require(pulls.first { $0.timestamp.latency > nanoseconds(3000) })
        #expect(abs(stretched.timestamp.latency - nanoseconds(3072)) < nanoseconds(2), "About 3072 frames at rate 2, got \(stretched.timestamp.latency)")
    }

    /// A flush drops the stretcher's audio: the source's sample time jumps so the clock re-anchors, and output resumes at
    /// the next source frame.
    @Test func flushDropsStretchedAudio() throws {
        let (output, source) = try makeOutput()
        output.setRate(0.5)
        try output.start()
        _ = try render(output, blocks: 20)
        let before = source.pulls.withLock { $0 }
        output.flush()
        #expect(output.engine.isRunning)
        let samples = try render(output, blocks: 1)
        let after = source.pulls.withLock { Array($0.dropFirst(before.count)) }
        let last = try #require(before.last)
        let first = try #require(after.first)
        #expect(first.timestamp.sampleTime > last.timestamp.sampleTime + Int64(last.frames), "Sample time jumps")
        #expect(samples.first == Float(last.timestamp.sampleTime) + Float(last.frames), "Resumes at the next frame")
    }
}
