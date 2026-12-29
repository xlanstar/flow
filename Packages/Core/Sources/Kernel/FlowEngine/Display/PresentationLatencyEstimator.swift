import FlowMedia
import Synchronization

/// Display latency that frame selection adds to the vsync's presentation time (docs/architecture/engine.md#clock-and-av-sync):
/// an exponential average of `presented − expected` reported by the presenter.
///
/// Engine state, not a statistic: `PlaybackStatistics` only reads it.
@_spi(Benchmark) public final class PresentationLatencyEstimator: Sendable {
    /// Samples above this are outliers (e.g. a stalled compositor), clamped so one cannot skew selection for long.
    static let maxSample: Int64 = 50_000_000

    private let average = Atomic<Int64>(0)

    public init() {}

    /// Current estimate in nanoseconds; any thread.
    @inline(__always)
    public var value: Int64 { average.load(ordering: .relaxed) }

    /// One presenter callback at a time (`PresenterClient.frameDidPresent`). Records one sample and returns it clamped.
    @discardableResult
    func record(expected: HostTime, presented: HostTime) -> Int64 {
        let sample = min(max(presented.nanoseconds(since: expected), 0), Self.maxSample)
        // Exponential average (1/8): smooths compositor jitter while following real latency changes.
        let latency = average.load(ordering: .relaxed)
        average.store(latency + (sample - latency) / 8, ordering: .relaxed)
        return sample
    }
}
