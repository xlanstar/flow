import Darwin
import FlowMedia
import FlowModuleAPI
import Testing

struct ColorAdjustTests {
    static func adjust(saturation: Double = 1, contrast: Double = 1, brightness: Double = 0, gamma: Double = 1) -> DisplayStep.ColorAdjust {
        DisplayStep.ColorAdjust(transfer: .smpte2084, saturation: saturation, contrast: contrast, brightness: brightness, gamma: gamma)
    }

    @Test func peakFollowsTheAdjustment() {
        #expect(abs(Self.adjust().peak(after: 1000) - 1000) < 1e-9)
        // Contrast doubles the encoded signal at SDR white: 2^2.4 times the light.
        #expect(abs(Self.adjust(contrast: 2).peak(after: 203) - 203 * pow(2, 2.4)) < 1e-9)
        // Gamma pivots on SDR white.
        #expect(abs(Self.adjust(gamma: 4).peak(after: 203) - 203) < 1e-9)
        #expect(Self.adjust(contrast: 0).peak(after: 1000) == 0)
    }

    /// Saturation can raise the largest component; lowering it cannot.
    @Test func peakAllowsForSaturation() {
        #expect(abs(Self.adjust(saturation: 2).peak(after: 203) - 203 * pow(2, 2.4)) < 1e-9)
        #expect(abs(Self.adjust(saturation: 0.5).peak(after: 203) - 203) < 1e-9)
    }
}
