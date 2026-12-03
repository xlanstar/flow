/// Exact frames per second: `numerator / denominator`, e.g. 24000/1001.
///
/// Rational like the container's rate, so `frameDuration` is exact; reduced, so equal rates compare and hash equal.
public struct FrameRate: Sendable, Hashable, CustomStringConvertible {
    public let numerator: Int32
    public let denominator: Int32

    public init(_ numerator: Int32, _ denominator: Int32 = 1) {
        precondition(numerator > 0 && denominator > 0, "FrameRate must be positive")
        let divisor = Int32(MediaTime.gcd(UInt64(numerator), UInt64(denominator)))
        self.numerator = numerator / divisor
        self.denominator = denominator / divisor
    }

    /// For pacing and display; use `frameDuration` for timing.
    public var perSecond: Double { Double(numerator) / Double(denominator) }

    /// One frame, exact.
    public var frameDuration: MediaTime { MediaTime(value: Int64(denominator), timescale: numerator) }

    public var description: String { denominator == 1 ? "\(numerator)" : "\(numerator)/\(denominator)" }
}
