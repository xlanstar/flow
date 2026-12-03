public import Foundation

/// Speed labels; the presets are the `steps` of `playback.rate`.
public enum PlaybackRates {
    /// E.g. "1×", "1.25×".
    public static func label(_ rate: Double, locale: Locale = .autoupdatingCurrent) -> String {
        let number = rate.formatted(.number.precision(.fractionLength(0...2)).locale(locale))
        return "\(number)×"
    }
}
