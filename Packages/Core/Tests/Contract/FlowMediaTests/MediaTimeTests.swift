import FlowMedia
import Foundation
import Testing

struct MediaTimeTests {
    @Test func equalValuesInDifferentTimescalesCompareAndHashEqual() {
        let a = MediaTime(value: 1, timescale: 2)
        let b = MediaTime(value: 45_000, timescale: 90_000)
        #expect(a == b)
        #expect(a.hashValue == b.hashValue)
        #expect(Set([a, b]).count == 1)
    }

    @Test func ordersAcrossTimescales() {
        let frame = MediaTime(value: 1001, timescale: 24_000) // 41.708 ms
        let audio = MediaTime(value: 2002, timescale: 48_000) // same instant
        let later = MediaTime(nanoseconds: 41_708_334)
        #expect(frame == audio)
        #expect(frame < later)
        #expect(MediaTime(value: -1, timescale: 3) < .zero)
    }

    @Test func repeatedAdditionDoesNotDrift() {
        let frameDuration = MediaTime(value: 1001, timescale: 30_000)
        var sum = MediaTime.zero
        for _ in 0..<30_000 { sum += frameDuration }
        #expect(sum == MediaTime(value: 1001, timescale: 1))
        #expect(sum == frameDuration * 30_000)
    }

    @Test func mixedTimescaleArithmeticUsesCommonMultiple() {
        let sum = MediaTime(value: 1, timescale: 3) + MediaTime(value: 1, timescale: 4)
        #expect(sum.timescale == 12)
        #expect(sum.value == 7)
        #expect(MediaTime(value: 1, timescale: 3) - MediaTime(value: 1, timescale: 3) == .zero)
    }

    @Test(arguments: [
        (FloatingPointRoundingRule.toNearestOrAwayFromZero, Int64(2), Int64(-2)),
        (.down, 1, -2),
        (.up, 2, -1),
        (.towardZero, 1, -1),
    ])
    func conversionRounds(rule: FloatingPointRoundingRule, positive: Int64, negative: Int64) {
        // 1.5 units of the target timescale.
        #expect(MediaTime(value: 3, timescale: 4).converted(to: 2, rounding: rule).value == positive)
        #expect(MediaTime(value: -3, timescale: 4).converted(to: 2, rounding: rule).value == negative)
    }

    @Test func nanosecondsAndSeconds() {
        let time = MediaTime(value: 3, timescale: 90_000)
        #expect(time.nanoseconds == 33_333)
        #expect(MediaTime(seconds: 1.5).nanoseconds == 1_500_000_000)
        #expect(MediaTime(seconds: 2, timescale: 1000).value == 2000)
    }

    @Test func largeValuesDoNotOverflowComparison() {
        let big = MediaTime(value: .max / 2, timescale: 1_000_000_000)
        let bigger = MediaTime(value: .max / 2, timescale: 999_999_999)
        #expect(big < bigger)
    }
}

struct HostTimeTests {
    @Test func machConversionRoundTrips() {
        let time = HostTime(nanoseconds: 1_234_567_890_000)
        let back = HostTime(machAbsoluteTime: time.machAbsoluteTime)
        #expect(back.nanoseconds.distance(to: time.nanoseconds).magnitude < 100)
    }

    @Test func advancedClampsAtZero() {
        #expect(HostTime(nanoseconds: 5).advanced(by: -10).nanoseconds == 0)
        #expect(HostTime(nanoseconds: 5).nanoseconds(since: HostTime(nanoseconds: 8)) == -3)
    }
}
