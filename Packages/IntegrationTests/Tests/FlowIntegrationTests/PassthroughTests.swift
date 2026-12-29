import FlowController
import FlowEngine
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import FlowTestSupport
import Synchronization
import Testing

/// docs/architecture/audio.md#passthrough with FFmpeg's packer: an output that takes the bursts plays them bit for bit,
/// whatever the volume, one after another at their repetition period.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct PassthroughTests {
    struct Clip: Sendable, CustomTestStringConvertible {
        var fixture: String
        var bursts: PCMFormat
        /// Words from one burst to the next.
        var period: Int

        var testDescription: String { fixture }
    }

    @Test(arguments: [
        Clip(fixture: "ac3-51.mp4", bursts: PCMFormat(sampleRate: 48_000, channelCount: 2, passthrough: .ac3), period: 1536 * 2),
        Clip(fixture: "eac3-51.mkv", bursts: PCMFormat(sampleRate: 192_000, channelCount: 2, passthrough: .eac3), period: 6144 * 2),
    ])
    func burstsReachTheOutputUnaltered(_ clip: Clip) async throws {
        let harness = Harness(display: false, passthrough: [clip.bursts])
        try harness.player.set(.audioPassthrough, to: true)
        try harness.player.set(.audioVolume, to: 50)
        try await harness.load(clip.fixture)
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(harness.session.activeComponents.audioDecoder == "ffmpeg-audio")
        let output = try #require(harness.outputs.last)
        #expect(output.format == clip.bursts)
        await harness.session.shutdown()
        try await checkBursts(output.captured.withLock { $0 }, of: clip)
    }

    /// Off the main actor: 800,000 samples take seconds on a slow machine, and every other test's player and waits would
    /// stop meanwhile.
    @concurrent
    private nonisolated func checkBursts(_ samples: [Float], of clip: Clip) async throws {
        let words = try samples.map { sample in
            let word = try #require(Int16(exactly: sample * 32_768), "A burst sample was changed: \(sample)")
            return UInt16(bitPattern: word)
        }
        // Silence before playback starts and after it ends.
        let start = try #require(words.indices.first { words[$0] == 0xF872 && words[$0 + 1] == 0x4E1F })
        var bursts = 0
        var position = start
        while position + 1 < words.count, words[position] == 0xF872, words[position + 1] == 0x4E1F {
            bursts += 1
            position += clip.period
        }
        // 2 s of audio, less a partial burst at the end.
        let expected = 2 * clip.bursts.sampleRate * clip.bursts.channelCount / clip.period
        #expect(abs(bursts - expected) <= 1, "\(bursts) consecutive bursts, expected ≈ \(expected)")
        #expect(words[min(position, words.count)...].allSatisfy { $0 == 0 }, "Silence after the last burst")
    }
}
