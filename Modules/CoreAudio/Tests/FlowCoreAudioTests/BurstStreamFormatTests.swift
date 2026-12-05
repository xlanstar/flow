@testable import FlowCoreAudio
import CoreAudio
import FlowMedia
import FlowModuleAPI
import Testing

struct BurstStreamFormatTests {
    static let ac3 = PCMFormat(sampleRate: 48_000, channelCount: 2, passthrough: .ac3)
    static let truehd = PCMFormat(sampleRate: 192_000, channelCount: 8, passthrough: .truehd)

    @Test("IEC 60958 AC-3 is chosen before non-mixable PCM, on whichever stream lists it")
    func prefersIEC60958() throws {
        let choice = try #require(BurstStreamFormat.choose(for: Self.ac3, among: [
            (100, [.pcmFloat(48_000), .pcm16(48_000)]),
            (101, [.ac3(44_100), .ac3(48_000)]),
        ]))
        #expect(choice.streamIndex == 1)
        #expect(choice.stream == 101)
        #expect(choice.format.mFormatID == kAudioFormat60958AC3)
        #expect(choice.format.mSampleRate == 48_000)
    }

    @Test("Non-mixable 16-bit PCM carries bursts no IEC 60958 AC-3 format takes, such as TrueHD's eight channels")
    func nonMixablePCM() throws {
        let choice = try #require(BurstStreamFormat.choose(for: Self.truehd, among: [
            (100, [.ac3(48_000), .pcm16(192_000, channels: 8, mixable: true), .pcm16(192_000, channels: 8)]),
        ]))
        #expect(choice.format.mFormatID == kAudioFormatLinearPCM)
        #expect(choice.format.mFormatFlags & kAudioFormatFlagIsNonMixable != 0)
        #expect(choice.format.mChannelsPerFrame == 8)
    }

    @Test("A format whose rate range holds the bursts' rate is set to that rate")
    func rateRange() throws {
        var anyRate = AudioStreamRangedDescription.ac3(0)
        anyRate.mSampleRateRange = AudioValueRange(mMinimum: 32_000, mMaximum: 192_000)
        let eac3 = PCMFormat(sampleRate: 192_000, channelCount: 2, passthrough: .eac3)
        let choice = try #require(BurstStreamFormat.choose(for: eac3, among: [(100, [anyRate])]))
        #expect(choice.format.mSampleRate == 192_000)
    }

    static let unusable: [AudioStreamRangedDescription] = [
        .pcmFloat(48_000),
        .pcm16(48_000, mixable: true),
        .ac3(44_100),
        .ac3(48_000, channels: 8),
        .ranged(kAudioFormatLinearPCM, kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsNonMixable, rate: 48_000, channels: 2, bits: 24),
        .ranged(kAudioFormat60958AC3, kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsBigEndian, rate: 48_000, channels: 2, bits: 16),
        .ranged(kAudioFormatAC3, 0, rate: 48_000, channels: 2, bits: 16),
    ]

    @Test("Mixable, float, other rate, channel count, sample size, or byte order, and raw AC-3, are never chosen", arguments: unusable)
    func rejects(_ format: AudioStreamRangedDescription) {
        #expect(BurstStreamFormat.choose(for: Self.ac3, among: [(100, [format])]) == nil)
    }

    @Test("Decoded audio has no burst format")
    func decodedAudio() {
        #expect(BurstStreamFormat.choose(for: PCMFormat(sampleRate: 48_000, channelCount: 2), among: [(100, [.ac3(48_000)])]) == nil)
    }
}
