import FlowMedia
import FlowUI
import Foundation
import Testing

struct FormattingTests {
    static let locale = Locale(identifier: "en_US_POSIX")

    struct ClockCase: Sendable, CustomTestStringConvertible {
        var seconds: Double
        var duration: Double?
        var expected: String
        var testDescription: String { "\(seconds) s of \(duration.map { "\($0) s" } ?? "unknown") → \(expected)" }
    }

    @Test(arguments: [
        ClockCase(seconds: 0, expected: "0:00"),
        ClockCase(seconds: 65, expected: "1:05"),
        ClockCase(seconds: 59.999, expected: "0:59"),
        ClockCase(seconds: -3, expected: "0:00"),
        ClockCase(seconds: 3725, expected: "1:02:05"),
        ClockCase(seconds: 65, duration: 3600, expected: "0:01:05"),
        ClockCase(seconds: 65, duration: 3599.9, expected: "1:05"),
    ])
    func clock(_ test: ClockCase) {
        let duration = test.duration.map { MediaTime(seconds: $0) }
        #expect(TimeFormatting.clock(MediaTime(seconds: test.seconds), duration: duration, locale: Self.locale) == test.expected)
    }

    @Test func spokenUsesWords() {
        #expect(TimeFormatting.spoken(MediaTime(seconds: 65.4), locale: Self.locale) == "1 minute, 5 seconds")
        #expect(TimeFormatting.spoken(MediaTime(seconds: 3725), locale: Self.locale) == "1 hour, 2 minutes, 5 seconds")
    }

    @Test(arguments: [(1.0, "1×"), (1.25, "1.25×"), (0.5, "0.5×"), (0.75, "0.75×")])
    func speedLabels(rate: Double, expected: String) {
        #expect(PlaybackRates.label(rate, locale: Self.locale) == expected)
    }
}
