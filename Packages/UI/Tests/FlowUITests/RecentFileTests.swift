@testable import FlowUI
import FlowMedia
import Foundation
import Testing

struct RecentFileTests {
    /// A Saturday, 2026-12-05 10:00 UTC.
    private let now = Date(timeIntervalSince1970: 1_796_464_800)

    @Test func progressNeedsAResumePointAndDuration() {
        var recent = file(URL(filePath: "/a.mkv"))
        #expect(recent.progress == nil)
        #expect(recent.remaining == nil)
        recent.resumePosition = MediaTime(seconds: 30)
        #expect(recent.progress == nil)
        #expect(recent.remaining == nil)
        recent.duration = MediaTime(seconds: 120)
        #expect(recent.progress == 0.25)
        #expect(recent.remaining == MediaTime(seconds: 90))
    }

    @Test func remainingIsNeverNegative() {
        var recent = file(URL(filePath: "/a.mkv"))
        recent.resumePosition = MediaTime(seconds: 130)
        recent.duration = MediaTime(seconds: 120)
        #expect(recent.progress == 1)
        #expect(recent.remaining == .zero)
    }

    @Test func briefTimeDropsSecondsFromAMinute() {
        let english = Locale(identifier: "en_US")
        #expect(TimeFormatting.brief(MediaTime(seconds: 40.9), locale: english) == "40 sec")
        #expect(TimeFormatting.brief(MediaTime(seconds: 17 * 60 + 10), locale: english) == "17 min")
        #expect(TimeFormatting.brief(MediaTime(seconds: 3900), locale: english) == "1 hr, 5 min")
    }

    @Test func daysGroupByWhenPlayed() throws {
        let calendar = try utcCalendar()
        let hour = 3600.0
        let day = 24 * hour
        let files = [
            file(URL(filePath: "/a.mkv"), playedAt: now - hour),
            file(URL(filePath: "/b.mkv"), playedAt: now - 9 * hour),
            file(URL(filePath: "/c.mkv"), playedAt: now - 11 * hour),
            file(URL(filePath: "/d.mkv"), playedAt: now - 3 * day),
            file(URL(filePath: "/e.mkv"), playedAt: now - 3 * day - hour),
            file(URL(filePath: "/f.mkv"), playedAt: now - 8 * day),
        ]
        let days = RecentFileDay.group(files, now: now, calendar: calendar)
        #expect(days.map(\.id) == [0, 1, 3, RecentFileDay.earlier])
        #expect(days.map { $0.files.map(\.url.lastPathComponent) } == [["a.mkv", "b.mkv"], ["c.mkv"], ["d.mkv", "e.mkv"], ["f.mkv"]])
    }

    /// A clock set back: played tomorrow.
    @Test func daysCountAFutureDateAsToday() throws {
        let days = try RecentFileDay.group([file(URL(filePath: "/a.mkv"), playedAt: now + 24 * 3600)], now: now, calendar: utcCalendar())
        #expect(days.map(\.id) == [0])
    }

    private func utcCalendar() throws -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        return calendar
    }

    private func file(_ url: URL, playedAt lastPlayed: Date = .now) -> RecentFile {
        RecentFile(url: url, lastPlayed: lastPlayed)
    }
}
