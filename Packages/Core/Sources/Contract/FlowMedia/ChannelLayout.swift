/// Channel arrangement of an audio stream, as the container or codec describes it; the decoded output is `PCMFormat`.
public enum ChannelLayout: Sendable, Equatable {
    /// One channel per position in the set, in the order of their bits (FFmpeg's native order, WAVEFORMATEXTENSIBLE).
    case positions(ChannelPositions)
    /// `count` channels whose positions are unknown or not in bit order (e.g. ambisonics); 0 if not even that is known.
    case unknown(count: Int)

    public static let mono = Self.positions(.frontCenter)
    public static let stereo = Self.positions([.frontLeft, .frontRight])

    public var channelCount: Int {
        switch self {
        case .positions(let positions): positions.rawValue.nonzeroBitCount
        case .unknown(let count): count
        }
    }
}

/// Speaker positions as bits: bit n is FFmpeg's `AVChannel` n, so bits 0–17 are WAVEFORMATEXTENSIBLE's
/// `dwChannelMask`. Positions without a constant keep their bit.
public struct ChannelPositions: OptionSet, Sendable, Hashable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public static let frontLeft = Self(rawValue: 1 << 0)
    public static let frontRight = Self(rawValue: 1 << 1)
    public static let frontCenter = Self(rawValue: 1 << 2)
    public static let lowFrequency = Self(rawValue: 1 << 3)
    public static let backLeft = Self(rawValue: 1 << 4)
    public static let backRight = Self(rawValue: 1 << 5)
    public static let frontLeftOfCenter = Self(rawValue: 1 << 6)
    public static let frontRightOfCenter = Self(rawValue: 1 << 7)
    public static let backCenter = Self(rawValue: 1 << 8)
    public static let sideLeft = Self(rawValue: 1 << 9)
    public static let sideRight = Self(rawValue: 1 << 10)
    public static let topCenter = Self(rawValue: 1 << 11)
    public static let topFrontLeft = Self(rawValue: 1 << 12)
    public static let topFrontCenter = Self(rawValue: 1 << 13)
    public static let topFrontRight = Self(rawValue: 1 << 14)
    public static let topBackLeft = Self(rawValue: 1 << 15)
    public static let topBackCenter = Self(rawValue: 1 << 16)
    public static let topBackRight = Self(rawValue: 1 << 17)
}
