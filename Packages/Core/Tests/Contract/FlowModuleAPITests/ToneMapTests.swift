import FlowMedia
import FlowModuleAPI
import Testing

struct ToneMapTests {
    @Test func eetfFollowsBT2390() {
        let eetf = DisplayStep.ToneMap(sourcePeak: 1000, targetPeak: nil).eetf(targetPeak: 203)
        #expect(eetf.sourceSignal == PerceptualQuantizer.signal(nits: 1000))
        #expect(abs(eetf.maxLuminance - 0.5806 / 0.7518) < 5e-4)
        #expect(eetf.kneeStart == 1.5 * eetf.maxLuminance - 0.5)
    }

    @Test func targetAboveSourceLeavesLight() {
        let eetf = DisplayStep.ToneMap(sourcePeak: 1000, targetPeak: 4000).eetf(targetPeak: 4000)
        #expect(eetf.maxLuminance == 1)
        #expect(eetf.kneeStart == 1)
    }
}
