public import FlowMedia
public import Foundation

/// Media time as text: clock style for display, words for VoiceOver.
public enum TimeFormatting {
    /// `m:ss`, or `h:mm:ss` once `time` or `duration` reaches an hour; whole seconds, rounded down.
    public static func clock(_ time: MediaTime, duration: MediaTime?, locale: Locale = .autoupdatingCurrent) -> String {
        let seconds = wholeSeconds(time)
        let showsHours = max(seconds, duration.map(wholeSeconds) ?? 0) >= 3600
        let pattern: Duration.TimeFormatStyle.Pattern = showsHours ? .hourMinuteSecond : .minuteSecond
        return Duration.seconds(seconds).formatted(.time(pattern: pattern).locale(locale))
    }

    /// Spoken form, e.g. "1 minute, 5 seconds".
    public static func spoken(_ time: MediaTime, locale: Locale = .autoupdatingCurrent) -> String {
        Duration.seconds(wholeSeconds(time))
            .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide).locale(locale))
    }

    /// Short form, e.g. "1 hr, 5 min"; seconds only under a minute.
    static func brief(_ time: MediaTime, locale: Locale = .autoupdatingCurrent) -> String {
        let seconds = wholeSeconds(time)
        let units: Set<Duration.UnitsFormatStyle.Unit> = seconds < 60 ? [.seconds] : [.hours, .minutes]
        return Duration.seconds(seconds).formatted(.units(allowed: units, width: .abbreviated).locale(locale))
    }

    static func wholeSeconds(_ time: MediaTime) -> Int64 {
        max(0, Int64(time.seconds.rounded(.down)))
    }
}
