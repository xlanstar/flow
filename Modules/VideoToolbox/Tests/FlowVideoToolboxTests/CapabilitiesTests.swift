import Testing

/// The probe behind `requiresVideoToolboxDecoder` (Capabilities.swift): a probe that always failed would skip its tests
/// everywhere.
struct CapabilitiesTests {
    @Test func decoderTraitFollowsTheSessionProbe() async throws {
        #expect(await videoToolboxMakesSession(for: "h264-aac.mp4"), "Every Mac decodes H.264")
        #expect(try await ConditionTrait.requiresVideoToolboxDecoder(for: "h264-aac.mp4").evaluate())
        #expect(await !videoToolboxMakesSession(for: "aac-audio-only.aac"), "No video track")
        #expect(try await !ConditionTrait.requiresVideoToolboxDecoder(for: "h264-aac.mp4", "aac-audio-only.aac").evaluate(), "Every fixture")
    }
}
