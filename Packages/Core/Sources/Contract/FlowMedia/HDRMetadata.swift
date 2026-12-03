/// Static HDR metadata of a stream (HDR10): mastering display (SMPTE ST 2086) and content light level (CTA-861.3).
///
/// Demuxers fill it from the container or the codec configuration record.
// Flat fields: each nested type adds synthesized Encodable and Equatable code to the binary (docs/benchmark.md#binary-size).
// Encodable only, for MCP, like `PlayerTrack`.
public struct HDRMetadata: Sendable, Equatable, Encodable {
    /// Mastering display red, green, and blue primaries, then white point, as CIE 1931 xy; empty if not signaled.
    public var displayPrimaries: [SIMD2<Double>]
    /// Mastering display luminance in cd/m²; `nil` if not signaled.
    public var displayLuminance: ClosedRange<Double>?
    /// Brightest pixel of the content in cd/m²; 0 if unknown (CTA-861.3).
    public var maxCLL: Int
    /// Brightest frame average of the content in cd/m²; 0 if unknown.
    public var maxFALL: Int

    public init(displayPrimaries: [SIMD2<Double>] = [], displayLuminance: ClosedRange<Double>? = nil, maxCLL: Int = 0, maxFALL: Int = 0) {
        self.displayPrimaries = displayPrimaries
        self.displayLuminance = displayLuminance
        self.maxCLL = maxCLL
        self.maxFALL = maxFALL
    }

    /// Nothing signaled.
    public var isEmpty: Bool { self == HDRMetadata() }
}
