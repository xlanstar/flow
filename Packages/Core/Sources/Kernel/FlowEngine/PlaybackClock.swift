import Darwin
public import FlowMedia
public import Synchronization

/// Linear map from host time to media time: `media + (host − hostTime) × rate`.
@_spi(Benchmark) public struct ClockAnchor: Sendable, Hashable {
    public var hostTime: HostTime
    /// Media time at `hostTime`, in nanoseconds.
    public var media: Int64
    /// Media nanoseconds per host nanosecond; 0 = stopped.
    public var rate: Double

    public init(hostTime: HostTime, media: Int64, rate: Double) {
        self.hostTime = hostTime
        self.media = media
        self.rate = rate
    }

    public static let stopped = ClockAnchor(hostTime: HostTime(nanoseconds: 0), media: 0, rate: 0)

    public var isRunning: Bool { rate != 0 }

    @inlinable
    public func media(at host: HostTime) -> Int64 {
        guard rate != 0 else { return media }
        let elapsed = host.nanoseconds(since: hostTime)
        // Rate 1 multiplies exactly; every reading starts from the anchor, so error never accumulates.
        return media &+ Int64((Double(elapsed) * rate).rounded(.down))
    }
}

/// Counts the writes to a `PlaybackClock`; a write `since` a version succeeds only if nothing was written after it.
@_spi(Benchmark) public struct ClockVersion: Equatable, Sendable {
    @usableFromInline let rawValue: UInt64

    @inlinable
    init(rawValue: UInt64) {
        self.rawValue = rawValue
    }
}

/// An anchor and its version, read at once.
@_spi(Benchmark) public struct ClockSnapshot: Sendable {
    public var anchor: ClockAnchor
    public var version: ClockVersion
}

/// Playback clock (docs/architecture/engine.md#時鐘與-av-同步): an anchor published as an atomic snapshot, read lock-free from any thread.
///
/// `SyncController` is its only writer. Readers never wait on a writer. The control plane writes with `set` and
/// `update`, which wait, yielding, only for an in-progress real-time write, and always take effect. A data-plane write
/// (`trySet(_:since:)`, `steer`) is wait-free and succeeds only if nothing was written since the version it read before
/// the state it decided from.
@_spi(Benchmark) public final class PlaybackClock: Sendable {
    public let hostClock: any HostClock

    // Each write fills the next of `slotCount` slots and then publishes `version`; a reader retries only if
    // writers lapped it while it was copying (needs `slotCount − 1` writes during one read).
    static let slotCount = 4
    private let words: InlineArray<12, Atomic<UInt64>> = InlineArray { _ in Atomic(0) }
    @usableFromInline let version = Atomic<UInt64>(0)
    private let writerBusy = Atomic<Bool>(false)

    /// Slew so the clock converges on the audio clock over this many nanoseconds.
    static let slewWindow: Double = 1_000_000_000
    /// Largest slew relative to the nominal rate; keeps video pacing smooth.
    static let maxSlew = 0.005
    /// Errors below this are jitter; no correction.
    static let deadBand: Int64 = 500_000
    /// Errors above this re-anchor immediately.
    static let hardResyncThreshold: Int64 = 50_000_000

    public init(hostClock: any HostClock = SystemHostClock(), anchor: ClockAnchor = .stopped) {
        self.hostClock = hostClock
        store(anchor, slot: 0)
    }

    // MARK: Read (any thread)

    /// The current version. A data-plane writer reads it before the state it decides from, so a control-plane write
    /// after that state changed makes its write fail; the state written before the version is visible.
    @inlinable
    public var currentVersion: ClockVersion {
        ClockVersion(rawValue: version.load(ordering: .acquiring))
    }

    /// The current anchor and its version.
    public func snapshot() -> ClockSnapshot {
        while true {
            let current = version.load(ordering: .acquiring)
            let anchor = load(slot: Int(current % UInt64(Self.slotCount)))
            atomicMemoryFence(ordering: .acquiring)
            let latest = version.load(ordering: .relaxed)
            if latest &- current < UInt64(Self.slotCount - 1) {
                return ClockSnapshot(anchor: anchor, version: ClockVersion(rawValue: current))
            }
        }
    }

    public func anchor() -> ClockAnchor {
        while true {
            let current = version.load(ordering: .acquiring)
            let anchor = load(slot: Int(current % UInt64(Self.slotCount)))
            atomicMemoryFence(ordering: .acquiring)
            let latest = version.load(ordering: .relaxed)
            if latest &- current < UInt64(Self.slotCount - 1) { return anchor }
        }
    }

    /// Media nanoseconds at `host`.
    @inline(__always)
    public func media(at host: HostTime) -> Int64 {
        anchor().media(at: host)
    }

    public func mediaTime(at host: HostTime) -> MediaTime {
        MediaTime(nanoseconds: media(at: host))
    }

    public func now() -> MediaTime {
        // The anchor before the time: a write between the two reads (a start heard in the future) then reads as the
        // anchor it replaced, not as the new one before it was written, which is earlier than either.
        let anchor = anchor()
        return MediaTime(nanoseconds: anchor.media(at: hostClock.now()))
    }

    // MARK: Write

    /// Control plane. Waits only for a concurrent real-time write (a few stores).
    public func set(_ anchor: ClockAnchor) {
        update { _ in anchor }
    }

    /// Control plane. Writes what `body` returns for the current anchor, unless `nil`; no other write runs meanwhile.
    public func update(_ body: (ClockAnchor) -> ClockAnchor?) {
        while !writerBusy.compareExchange(expected: false, desired: true, ordering: .acquiring).exchanged {
            // Yields rather than spins: a preempted writer needs this core more than the control plane.
            sched_yield()
        }
        let current = version.load(ordering: .relaxed)
        if let anchor = body(load(slot: Int(current % UInt64(Self.slotCount)))) {
            publish(anchor)
        } else {
            writerBusy.store(false, ordering: .releasing)
        }
    }

    /// Real-time safe: writes `anchor` only if nothing was written since `version` and no other write is in progress.
    @discardableResult
    public func trySet(_ anchor: ClockAnchor, since version: ClockVersion) -> Bool {
        guard writerBusy.compareExchange(expected: false, desired: true, ordering: .acquiring).exchanged else { return false }
        guard self.version.load(ordering: .relaxed) == version.rawValue else {
            writerBusy.store(false, ordering: .releasing)
            return false
        }
        publish(anchor)
        return true
    }

    /// Control plane. Stops at the current media time.
    public func pause() {
        // The time under the writer flag, as `now()` reads the anchor first: no write lands between the two.
        update { current in
            let host = hostClock.now()
            return ClockAnchor(hostTime: host, media: current.media(at: host), rate: 0)
        }
    }

    /// Control plane. Holds at `media` (e.g. a seek target) until started.
    public func hold(at media: Int64) {
        set(ClockAnchor(hostTime: hostClock.now(), media: media, rate: 0))
    }

    /// Control plane. Runs from `media` at `rate`, starting now.
    public func start(at media: Int64, rate: Double) {
        set(ClockAnchor(hostTime: hostClock.now(), media: media, rate: rate))
    }

    /// Control plane. Re-anchors at the current media time with `rate` if running; media time stays continuous.
    public func changeRate(to rate: Double) {
        // Stopped, it writes nothing (whoever starts the clock sets its rate), so it takes no writer flag: holding it
        // would fail a concurrent `trySet` that is not tried again, such as the first frame's hold. A write that stops
        // the clock after this check is checked again in `update`.
        guard anchor().isRunning else { return }
        let host = hostClock.now()
        update { current in
            current.isRunning ? ClockAnchor(hostTime: host, media: current.media(at: host), rate: rate) : nil
        }
    }

    /// Data plane. Pulls the clock toward the audio clock: `media` is heard at `host`, played at `rate`. Writes only if
    /// nothing was written since `version`; returns whether it wrote.
    ///
    /// Small errors slew the rate (media time stays continuous); large errors, a stopped clock, or `resync`
    /// re-anchor. A running clock never steps back by less than `hardResyncThreshold`.
    @discardableResult
    public func steer(toward media: Int64, heardAt host: HostTime, rate: Double, resync: Bool, since version: ClockVersion) -> Bool {
        let current = anchor()
        let now = hostClock.now()
        let error = media &- current.media(at: host)

        if resync || !current.isRunning || error.magnitude > UInt64(Self.hardResyncThreshold) {
            let target = ClockAnchor(hostTime: host, media: media, rate: rate)
            let previous = current.media(at: now)
            let proposed = target.media(at: now)
            if current.isRunning, proposed < previous, previous - proposed <= Self.hardResyncThreshold {
                // A small step back while running would repeat frames; stay continuous and let slewing catch up.
                // A stopped clock (start, seek, resume) takes the audio anchor exactly.
                return trySet(ClockAnchor(hostTime: now, media: previous, rate: rate), since: version)
            }
            return trySet(target, since: version)
        }

        var desired = rate
        if error.magnitude > UInt64(Self.deadBand) {
            let correction = min(max(Double(error) / Self.slewWindow, -Self.maxSlew * rate), Self.maxSlew * rate)
            desired = rate + correction
        }
        guard desired != current.rate else { return false }
        return trySet(ClockAnchor(hostTime: now, media: current.media(at: now), rate: desired), since: version)
    }

    // MARK: Storage

    private func publish(_ anchor: ClockAnchor) {
        let next = version.load(ordering: .relaxed) &+ 1
        // Orders the previous version store before this slot's field stores, so a lapped reader notices.
        atomicMemoryFence(ordering: .releasing)
        store(anchor, slot: Int(next % UInt64(Self.slotCount)))
        version.store(next, ordering: .releasing)
        writerBusy.store(false, ordering: .releasing)
    }

    private func store(_ anchor: ClockAnchor, slot: Int) {
        words[slot * 3].store(anchor.hostTime.nanoseconds, ordering: .relaxed)
        words[slot * 3 + 1].store(UInt64(bitPattern: anchor.media), ordering: .relaxed)
        words[slot * 3 + 2].store(anchor.rate.bitPattern, ordering: .relaxed)
    }

    private func load(slot: Int) -> ClockAnchor {
        ClockAnchor(
            hostTime: HostTime(nanoseconds: words[slot * 3].load(ordering: .relaxed)),
            media: Int64(bitPattern: words[slot * 3 + 1].load(ordering: .relaxed)),
            rate: Double(bitPattern: words[slot * 3 + 2].load(ordering: .relaxed))
        )
    }
}
