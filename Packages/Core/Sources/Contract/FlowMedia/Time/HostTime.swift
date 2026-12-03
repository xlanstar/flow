import Darwin

/// Point on the host clock (`mach_absolute_time` domain) in nanoseconds.
///
/// Audio timestamps (`mHostTime`) and display link timestamps (`CACurrentMediaTime` seconds) share this domain.
public struct HostTime: Sendable, Hashable, Comparable {
    public var nanoseconds: UInt64

    @inlinable
    public init(nanoseconds: UInt64) {
        self.nanoseconds = nanoseconds
    }

    /// From `mach_absolute_time` ticks, e.g. `AudioTimeStamp.mHostTime`.
    public init(machAbsoluteTime ticks: UInt64) {
        let timebase = HostTimebase.info
        let product = ticks.multipliedFullWidth(by: UInt64(timebase.numer))
        nanoseconds = UInt64(timebase.denom).dividingFullWidth(product).quotient
    }

    /// From `CACurrentMediaTime()`-style seconds, e.g. `CAMetalDisplayLink.Update.targetTimestamp`.
    public init(seconds: Double) {
        nanoseconds = UInt64(max(seconds, 0) * 1e9)
    }

    public var machAbsoluteTime: UInt64 {
        let timebase = HostTimebase.info
        let product = nanoseconds.multipliedFullWidth(by: UInt64(timebase.denom))
        return UInt64(timebase.numer).dividingFullWidth(product).quotient
    }

    public var seconds: Double { Double(nanoseconds) / 1e9 }

    /// Shifts by a signed nanosecond offset, clamping at 0.
    @inlinable
    public func advanced(by nanoseconds: Int64) -> HostTime {
        HostTime(nanoseconds: nanoseconds >= 0
            ? self.nanoseconds &+ UInt64(nanoseconds)
            : self.nanoseconds - min(self.nanoseconds, nanoseconds.magnitude))
    }

    /// Signed distance `self - other` in nanoseconds.
    @inlinable
    public func nanoseconds(since other: HostTime) -> Int64 {
        Int64(bitPattern: nanoseconds &- other.nanoseconds)
    }

    @inlinable
    public static func < (lhs: HostTime, rhs: HostTime) -> Bool { lhs.nanoseconds < rhs.nanoseconds }
}

/// Source of the current host time and of waits on it; inject a virtual clock in tests.
public protocol HostClock: Sendable {
    /// Any thread, including real-time threads; must not allocate or lock.
    func now() -> HostTime
    /// Control plane. Suspends until `now()` reaches `deadline`.
    /// - Throws: `CancellationError` if the task is cancelled first.
    func sleep(until deadline: HostTime) async throws
}

/// `mach_absolute_time`.
public struct SystemHostClock: HostClock {
    public init() {
        // Resolve the timebase now so the first `now()` on a real-time thread does not run the lazy initializer.
        _ = HostTimebase.info
    }

    public func now() -> HostTime {
        HostTime(machAbsoluteTime: mach_absolute_time())
    }

    /// `SuspendingClock` counts the same uptime as `mach_absolute_time`.
    public func sleep(until deadline: HostTime) async throws {
        let remaining = max(deadline.nanoseconds(since: now()), 0)
        try await Task.sleep(for: .nanoseconds(remaining), clock: .suspending)
    }
}

enum HostTimebase {
    static let info: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()
}
