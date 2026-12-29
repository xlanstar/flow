import FlowMedia
import FlowModuleAPI

/// The media time a vsync shows (docs/architecture/engine.md#clock-and-av-sync), from one clock read: the clock at the time
/// its image is presented. A stopped clock goes to the `SyncController`, which may start it. Render thread only.
final class DisplayTimebase {
    /// Media time (nanoseconds) and whether the clock runs, from the same read.
    struct Time {
        var media: Int64
        var isRunning: Bool
    }

    private let sync: SyncController
    /// `sync.clock`, held here so a read does not retain it.
    private let clock: PlaybackClock
    private let latency: PresentationLatencyEstimator
    /// A clock write the last read needed failed; the next read tries again, so vsync must not stop yet.
    private(set) var isPending = false

    init(sync: SyncController, latency: PresentationLatencyEstimator) {
        self.sync = sync
        clock = sync.clock
        self.latency = latency
    }

    /// When the image of `timing` becomes visible: its presentation time plus the measured presentation latency.
    @inline(__always)
    func displayTime(of timing: VSyncTiming) -> HostTime {
        timing.presentationTime.advanced(by: latency.value)
    }

    /// The media time at `host` in `generation`.
    @inline(__always)
    func time(at host: HostTime, generation: Generation) -> Time {
        let snapshot = clock.snapshot()
        let anchor = snapshot.anchor
        if anchor.isRunning { return Time(media: anchor.media(at: host), isRunning: true) }
        isPending = !sync.displayFoundClockStopped(snapshot, generation: generation)
        return Time(media: anchor.media, isRunning: false)
    }
}
