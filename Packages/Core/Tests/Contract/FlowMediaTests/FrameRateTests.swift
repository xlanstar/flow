import FlowMedia
import Testing

struct FrameRateTests {
    @Test func frameDurationIsExact() {
        let rate = FrameRate(24_000, 1001)
        #expect(rate.frameDuration == MediaTime(value: 1001, timescale: 24_000))
        #expect(rate.frameDuration * 24_000 == MediaTime(value: 1001, timescale: 1), "No drift over 24000 frames")
        #expect(abs(rate.perSecond - 23.976) < 0.001)
    }

    @Test func reducesSoEqualRatesMatch() {
        #expect(FrameRate(60, 2) == FrameRate(30))
        #expect(FrameRate(60, 2).hashValue == FrameRate(30).hashValue)
        #expect(FrameRate(48_000, 2002) == FrameRate(24_000, 1001))
        #expect(FrameRate(30).description == "30")
        #expect(FrameRate(48_000, 2002).description == "24000/1001")
    }
}
