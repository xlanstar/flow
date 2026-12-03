/// Exact media timestamp: `value / timescale` seconds.
///
/// Integer arithmetic only, so repeated additions do not accumulate rounding error.
/// Values with different timescales compare and hash by their rational value.
public struct MediaTime: Sendable, CustomStringConvertible {
    public var value: Int64
    /// Units per second; always > 0.
    public var timescale: Int32

    /// Timescale of `init(nanoseconds:)` and the clock.
    public static let nanosecondTimescale: Int32 = 1_000_000_000
    public static let zero = MediaTime(value: 0, timescale: 1)

    public init(value: Int64, timescale: Int32) {
        precondition(timescale > 0, "MediaTime timescale must be positive")
        self.value = value
        self.timescale = timescale
    }

    public init(nanoseconds: Int64) {
        self.init(value: nanoseconds, timescale: Self.nanosecondTimescale)
    }

    /// Rounds `seconds` to the nearest unit of `timescale`.
    public init(seconds: Double, timescale: Int32 = MediaTime.nanosecondTimescale) {
        self.init(value: Int64((seconds * Double(timescale)).rounded()), timescale: timescale)
    }

    /// For display and logging; use `MediaTime` arithmetic for timing.
    public var seconds: Double { Double(value) / Double(timescale) }

    /// Nearest nanosecond.
    @inlinable
    public var nanoseconds: Int64 {
        if timescale == Self.nanosecondTimescale { return value }
        return Self.scale(value, from: timescale, to: Self.nanosecondTimescale, rounding: .toNearestOrAwayFromZero)
    }

    /// Same instant in another timescale.
    /// - Parameter rounding: `.toNearestOrAwayFromZero`, `.down`, `.up`, or `.towardZero`.
    public func converted(to newTimescale: Int32, rounding: FloatingPointRoundingRule = .toNearestOrAwayFromZero) -> MediaTime {
        if newTimescale == timescale { return self }
        return MediaTime(value: Self.scale(value, from: timescale, to: newTimescale, rounding: rounding), timescale: newTimescale)
    }

    public var description: String { "\(seconds)s (\(value)/\(timescale))" }

    // `value * to / from` without intermediate overflow.
    @usableFromInline
    static func scale(_ value: Int64, from: Int32, to: Int32, rounding: FloatingPointRoundingRule) -> Int64 {
        let product = value.multipliedFullWidth(by: Int64(to))
        let divisor = Int64(from)
        let (quotient, remainder) = divisor.dividingFullWidth(product)
        guard remainder != 0 else { return quotient }
        // Truncation was toward zero; the true value lies on the remainder's side.
        let positive = remainder > 0
        switch rounding {
        case .towardZero:
            return quotient
        case .down:
            return positive ? quotient : quotient - 1
        case .up:
            return positive ? quotient + 1 : quotient
        default:
            let twice = remainder.magnitude * 2
            guard twice >= divisor.magnitude else { return quotient }
            return positive ? quotient + 1 : quotient - 1
        }
    }
}

extension MediaTime: Comparable, Hashable {
    // Cross-multiplication in 128 bits: exact for any value and timescale.
    @inlinable
    static func crossCompare(_ lhs: MediaTime, _ rhs: MediaTime) -> Int {
        if lhs.timescale == rhs.timescale {
            return lhs.value < rhs.value ? -1 : (lhs.value == rhs.value ? 0 : 1)
        }
        let left = lhs.value.multipliedFullWidth(by: Int64(rhs.timescale))
        let right = rhs.value.multipliedFullWidth(by: Int64(lhs.timescale))
        if left.high != right.high { return left.high < right.high ? -1 : 1 }
        if left.low != right.low { return left.low < right.low ? -1 : 1 }
        return 0
    }

    @inlinable
    public static func < (lhs: MediaTime, rhs: MediaTime) -> Bool { crossCompare(lhs, rhs) < 0 }

    @inlinable
    public static func == (lhs: MediaTime, rhs: MediaTime) -> Bool { crossCompare(lhs, rhs) == 0 }

    public func hash(into hasher: inout Hasher) {
        let divisor = Self.gcd(value.magnitude, UInt64(timescale))
        hasher.combine(value / Int64(divisor))
        hasher.combine(UInt64(timescale) / divisor)
    }

    static func gcd(_ a: UInt64, _ b: UInt64) -> UInt64 {
        var (a, b) = (a, b)
        while b != 0 { (a, b) = (b, a % b) }
        return a
    }
}

extension MediaTime {
    /// Exact when the timescales share a common multiple ≤ `Int32.max`; otherwise rounds to the larger timescale.
    public static func + (lhs: MediaTime, rhs: MediaTime) -> MediaTime {
        let scale = commonTimescale(lhs.timescale, rhs.timescale)
        return MediaTime(value: lhs.converted(to: scale).value + rhs.converted(to: scale).value, timescale: scale)
    }

    public static func - (lhs: MediaTime, rhs: MediaTime) -> MediaTime {
        lhs + -rhs
    }

    public static prefix func - (time: MediaTime) -> MediaTime {
        MediaTime(value: -time.value, timescale: time.timescale)
    }

    public static func += (lhs: inout MediaTime, rhs: MediaTime) { lhs = lhs + rhs }
    public static func -= (lhs: inout MediaTime, rhs: MediaTime) { lhs = lhs - rhs }

    /// `count` repetitions of `time`, e.g. frame index × frame duration.
    public static func * (time: MediaTime, count: Int64) -> MediaTime {
        MediaTime(value: time.value * count, timescale: time.timescale)
    }

    static func commonTimescale(_ a: Int32, _ b: Int32) -> Int32 {
        if a == b { return a }
        let lcm = UInt64(a) / gcd(UInt64(a), UInt64(b)) * UInt64(b)
        return lcm <= UInt64(Int32.max) ? Int32(lcm) : max(a, b)
    }
}
