import FlowController
@_spi(Testing) import FlowEngine
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import FlowTestSupport
import Synchronization
import Testing

/// docs/architecture/audio.md#passthrough: the bursts reach an output that takes them unaltered; otherwise, and at any
/// rate but 1, the track is decoded for an output of PCM, switching outputs as that changes and decoding again from the
/// position.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct PassthroughTests {
    static let bursts = MockAudioDecoderFactory.bursts(of: .aac)
    static let stereo = PCMFormat(sampleRate: 48_000, channelCount: 2)

    /// Passthrough on, an output that takes the mock's bursts, and a decoder factory that packs.
    func harness(supported: Bool = true, decoder: MockAudioDecoderFactory = MockAudioDecoderFactory(packs: true)) throws -> Harness {
        let harness = Harness(media: MockMedia(duration: 3), audioDecoders: [decoder], passthrough: supported ? [Self.bursts] : [])
        try harness.player.set(.audioPassthrough, to: true)
        return harness
    }

    func formats(_ harness: Harness) -> [PCMFormat] {
        harness.outputs.outputs.withLock { $0.map(\.format) }
    }

    @Test func burstsPlayUnaltered() async throws {
        let harness = try harness()
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .playing && harness.outputs.last?.peak == 0.25 })
        let output = try #require(harness.outputs.last)
        #expect(output.format == Self.bursts)
        #expect(harness.audioDecoders[0].counters.outputs.withLock { $0 } == [Self.bursts])

        // No gain: the receiver sets the volume. Muted, the bursts become silence.
        try harness.player.set(.audioVolume, to: 50)
        try await Task.sleep(for: .milliseconds(100))
        #expect(output.peak == 0.25)
        try harness.player.set(.audioMute, to: true)
        #expect(await harness.wait { output.peak == 0 })
        try harness.player.set(.audioMute, to: false)
        #expect(await harness.wait { output.peak == 0.25 })
        await harness.session.shutdown()
    }

    @Test func decodesWhenNoOutputTakesTheBursts() async throws {
        let harness = try harness(supported: false)
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .playing && harness.outputs.last?.peak == 0.25 })
        #expect(formats(harness) == [Self.stereo])
        #expect(harness.audioDecoders[0].counters.outputs.withLock { $0 } == [Self.stereo])
        await harness.session.shutdown()
    }

    /// Another rate needs time-stretch, which bursts cannot take: the track is decoded until the rate is 1 again. Each
    /// switch decodes again from the position, not a seek.
    @Test func otherRatesDecode() async throws {
        let harness = try harness()
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .playing && harness.outputs.last?.format == Self.bursts })

        try harness.player.set(.playbackRate, to: 1.5)
        #expect(await harness.wait { formats(harness) == [Self.bursts, Self.stereo] && harness.outputs.last?.peak == 0.25 })
        let output = try #require(harness.outputs.last)
        #expect(output.rate.withLock { $0 } == 1.5)
        #expect(await harness.wait { harness.runtime.renders.firstPTSByGeneration.withLock { $0[2] } != nil })

        try harness.player.set(.playbackRate, to: 1.25)
        try await Task.sleep(for: .milliseconds(100))
        #expect(harness.outputs.outputs.withLock { $0.count } == 2, "Still decoding")

        try harness.player.set(.playbackRate, to: 1)
        #expect(await harness.wait { formats(harness) == [Self.bursts, Self.stereo, Self.bursts] })
        #expect(await harness.wait { harness.session.state == .playing && harness.outputs.last?.peak == 0.25 })
        #expect(!harness.events.contains { if case .seek = $0 { true } else { false } })
        #expect(harness.runtime.renders.generationRegressions.load(ordering: .relaxed) == 0)
        #expect(await harness.wait { harness.audioDecoders[0].counters.live.load(ordering: .relaxed) == 1 }, "Old decoders are released")
        #expect(await harness.wait { PlayerSessionTests.runningAudioDecodeThreads(harness) == 1 })
        await harness.session.shutdown()
    }

    @Test func turningPassthroughOffDecodes() async throws {
        let harness = try harness()
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.session.state == .ready && harness.outputs.last?.format == Self.bursts })

        try harness.player.set(.audioPassthrough, to: false)
        #expect(await harness.wait { formats(harness) == [Self.bursts, Self.stereo] })
        // Paused stays paused; playing goes on with decoded audio.
        try await Task.sleep(for: .milliseconds(100))
        #expect(harness.session.state == .ready)
        #expect(harness.outputs.last?.audiblePulls.load(ordering: .relaxed) == 0)
        try await harness.player.execute(.play)
        #expect(await harness.wait { harness.session.state == .playing && harness.outputs.last?.peak == 0.25 })
        await harness.session.shutdown()
    }

    /// The device stops taking the bursts (e.g. output switched to the built-in speakers): the track is decoded.
    @Test func deviceWithoutPassthroughDecodes() async throws {
        let harness = try harness()
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .playing && harness.outputs.last?.format == Self.bursts })
        let output = try #require(harness.outputs.last)

        harness.outputs.passthrough.withLock { $0 = [] }
        output.changeDevice(to: output.format)
        #expect(await harness.wait { formats(harness) == [Self.bursts, Self.stereo] && harness.outputs.last?.peak == 0.25 })
        #expect(harness.session.state == .playing)

        // A device that takes them again: passed through again.
        harness.outputs.passthrough.withLock { $0 = [Self.bursts] }
        try #require(harness.outputs.last).changeDevice(to: Self.stereo)
        #expect(await harness.wait { formats(harness) == [Self.bursts, Self.stereo, Self.bursts] })
        await harness.session.shutdown()
    }

    /// A packer that fails is not tried again for the track.
    @Test func failedPackerDecodes() async throws {
        let harness = try harness(decoder: MockAudioDecoderFactory(packs: true, packerFailsAfterPackets: 20))
        try await harness.start()
        #expect(await harness.wait { formats(harness) == [Self.bursts, Self.stereo] && harness.outputs.last?.peak == 0.25 })
        #expect(harness.session.state == .playing)

        try harness.player.set(.playbackRate, to: 2)
        try harness.player.set(.playbackRate, to: 1)
        try await Task.sleep(for: .milliseconds(200))
        #expect(formats(harness) == [Self.bursts, Self.stereo])
        await harness.session.shutdown()
    }
}
