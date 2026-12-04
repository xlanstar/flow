import FlowMedia
import FlowModuleAPI
import Synchronization

/// display-resample on the Render thread (docs/architecture/engine.md#時鐘與-av-同步): given a cadence of p/q refreshes
/// per frame, locks the clock to the display, so each frame shows exactly its refreshes and audio follows the clock.
///
/// - The refresh grid counts slots of the display's top rate from presentation times, so the callback rate (24 or
///   120 Hz) does not matter and skipped callbacks neither speed up nor slow down the clock.
/// - Locked, slot `j` shows media `media₀ + (j − j₀) × V` (V: media per refresh); frames are chosen against it with a
///   bias that puts frame boundaries midway between slots. The clock is never stepped: its rate is the measured
///   refresh rate's, slewed by at most `maximumSlew` (`maximumCatchUpSlew` while far off) toward the lattice plus the
///   offset that centres the A/V offset.
///   If the grid moves against the clock by over a quarter refresh (a slip), the lattice starts again from the clock.
/// - It locks after the conditions held for `holdDuration` (longer after a fault), leaves when one fails, and every
///   write is based on its own last one, so a pause, seek, rate change, or audio fault unlocks it instead.
///
/// Render thread only; allocation-free.
final class DisplaySync {
    /// The conditions hold this long before locking.
    static let holdDuration: Int64 = 1_000_000_000
    /// After a fault, the hold starts here and doubles with each fault up to `maximumFaultHold`.
    static let faultHold: Int64 = 10_000_000_000
    static let maximumFaultHold: Int64 = 160_000_000_000
    /// Locked this long, the fault backoff starts over.
    static let backoffReset: Int64 = 60_000_000_000
    /// Measured video speed within this of 1 to lock, and `leaveBand` to stay locked.
    static let enterBand = 0.01
    static let leaveBand = 0.012
    /// The clock's rate stays within this of the measured refresh rate's.
    static let maximumSlew = 1e-4
    /// While the clock is over `catchUpStart` off, until under `catchUpEnd`: closes the up to ±V/2 a lock starts with
    /// (20.8 ms at 24 Hz callbacks) in about 40 s, 0.9 cents.
    static let maximumCatchUpSlew = 5e-4
    static let catchUpStart = 2_000_000.0
    static let catchUpEnd = 1_000_000.0
    /// The slew changes by at most this per second, so pitch glides rather than steps.
    static let slewChangePerSecond = 1e-3
    /// The slew is the clock's error over this many nanoseconds, up to its limit: 200 µs or more slews at `maximumSlew`.
    static let slewTime = 2e9
    /// Below `settleError` the clock runs at the measured rate; it slews again above `unsettleError`.
    static let settleError = 50_000.0
    static let unsettleError = 150_000.0
    /// Rate changes below this (relative) are not written.
    static let rateStep = 1e-5
    /// More irregular intervals than this among the last 64 leave.
    static let maximumIrregular = 8
    /// A vsync this long after the previous one re-derives the lattice from the clock, without counting a slip.
    static let gap: Int64 = 250_000_000
    /// The presentation latency taken at lock follows the estimate only once it stayed this far away for
    /// `latencyPersistence` (a late present moves the estimate for a moment), then for `latencyFollowTime` while it settles.
    static let latencyStep: Int64 = 2_000_000
    static let latencyPersistence: Int64 = 500_000_000
    static let latencyFollowTime: Int64 = 1_000_000_000
    /// While audio drives, the clock's error against it must be below this to lock.
    static let audioErrorLimit: Int64 = 2_000_000
    /// Callbacks with the same slot count in a row that make it the callback rate.
    static let callbackRun = 8

    /// What a locked vsync shows: frames up to `threshold`, and the clock's `media` for everything else.
    struct Time {
        var threshold: Int64
        var media: Int64
    }

    private let shared: PlaybackAtomics
    private let sync: SyncController
    /// `sync.clock`, held here so a read does not retain it.
    private let clock: PlaybackClock
    private let latency: PresentationLatencyEstimator

    private var cadence: DisplayCadence?
    /// Media nanoseconds per refresh (V).
    private var mediaPerRefresh = 0.0
    private var grid = RefreshGrid()
    private var lattice: Lattice?
    /// Slots per callback, once `callbackRun` callbacks in a row agree.
    private var callbackSlots: Int64 = 1
    private var slotRun: (slots: Int64, count: Int) = (0, 0)
    /// Since when the conditions held, and whether for long enough.
    private var holdStart: HostTime?
    private var holdSatisfied = false
    /// Faults since the last long lock.
    private var faultLevel = 0
    private var seenFaults: UInt32
    private var seenDriftLimits: UInt32
    private var serial: UInt32 = 0
    private var published = DisplayLock(bits: 0)

    init(sync: SyncController, shared: PlaybackAtomics, latency: PresentationLatencyEstimator) {
        self.shared = shared
        self.sync = sync
        clock = sync.clock
        self.latency = latency
        seenFaults = shared.displaySyncFaults.load(ordering: .relaxed)
        seenDriftLimits = shared.displaySyncDriftLimits.load(ordering: .relaxed)
    }

    var isLocked: Bool { lattice != nil }

    /// The cadence the display is paced at; `nil` without one. A new one leaves and starts the hold over.
    func setCadence(_ cadence: DisplayCadence?) {
        guard cadence != self.cadence else { return }
        unlock(.condition)
        if self.cadence?.refreshRate != cadence?.refreshRate { grid = RefreshGrid(refreshRate: cadence?.refreshRate ?? 60) }
        self.cadence = cadence
        mediaPerRefresh = cadence?.mediaPerRefresh ?? 0
        if cadence == nil { publish(generation: published.generation, armed: false) }
    }

    /// A vsync of `generation`, with a cadence: the lattice's time if locked, else `nil` (`DisplayTimebase` and its
    /// hysteresis apply).
    func update(_ timing: VSyncTiming, generation: Generation, frames: FrameScheduler) -> Time? {
        guard cadence != nil else { return nil }
        // Before the state it decides from, so a pause or seek after it makes the clock write fail.
        let snapshot = clock.snapshot()
        let now = timing.presentationTime
        let step = grid.add(now, locked: lattice != nil)
        followCallbackRate(step)
        if lattice != nil {
            if let reason = leaveReason(version: snapshot.version, generation: generation) {
                unlock(reason)
            } else if let time = tick(at: now, snapshot: snapshot, step: step, frames: frames) {
                return time
            }
        } else if takeAudioFault() {
            penalize()
        }
        publish(generation: generation, armed: true)
        guard holds(at: now), step.isOnGrid, canLock(snapshot.anchor, generation: generation) else { return nil }
        return lock(at: now, snapshot: snapshot, generation: generation, frames: frames)
    }

    /// `frames` chose at the lattice's last time; measures the A/V offset from each frame shown whole.
    func didSelect(changed: Bool, frames: FrameScheduler) {
        guard changed, var lattice else { return }
        let pts = frames.currentPTS
        if let first = lattice.firstShown, frames.dropped == 0 {
            // Midpoint of where it showed against the midpoint of its own interval, both in media time.
            let late = (first.lattice + lattice.current) / 2 - Double(first.pts &+ pts) / 2
            lattice.offset = lattice.offset.map { $0 + (-late - $0) / 8 } ?? -late
        }
        lattice.firstShown = (lattice.current, pts)
        self.lattice = lattice
    }

    /// Vsync, or the stall fallback, stopped: video drained, or paused. A stall alone keeps the lock: the clock runs on,
    /// and the next vsync finds what changed meanwhile.
    @inline(never)
    func vsyncDidStop() {
        unlock(.soft)
    }

    // MARK: Vsync

    /// The video's speed at the measured refresh rate, over the playback rate.
    private var measuredSpeed: Double {
        mediaPerRefresh / grid.period / (cadence?.rate ?? 1)
    }

    /// The conditions that must hold for `holdDuration` first: a cadence for the current rate, a converged and regular
    /// grid, the speed within `enterBand`, and no passthrough. Updates the hold; returns whether it is satisfied.
    private func holds(at now: HostTime) -> Bool {
        guard let cadence, cadence.rate == shared.rate, grid.isConverged, grid.irregularCount <= Self.maximumIrregular,
              abs(measuredSpeed - 1) <= Self.enterBand, !shared.audioPassthrough.load(ordering: .relaxed)
        else {
            holdStart = nil
            holdSatisfied = false
            return false
        }
        guard !holdSatisfied else { return true }
        let start = holdStart ?? now
        holdStart = start
        holdSatisfied = now.nanoseconds(since: start) >= holdDuration
        return holdSatisfied
    }

    private var holdDuration: Int64 {
        guard faultLevel > 0 else { return Self.holdDuration }
        return min(Self.faultHold << min(faultLevel - 1, 8), Self.maximumFaultHold)
    }

    /// Playback runs the generation's clock, video has not drained, and audio, if it drives, is on the clock.
    private func canLock(_ anchor: ClockAnchor, generation: Generation) -> Bool {
        guard anchor.isRunning, shared.isPlaying, shared.clockStarted.isSet(for: generation),
              !shared.videoDrained.isSet(for: generation) else { return false }
        guard shared.hasAudio, !shared.audioDrained.isSet(for: generation) else { return true }
        guard let error = shared.audioClockError(in: generation) else { return false }
        return error < Self.audioErrorLimit
    }

    private func lock(at now: HostTime, snapshot: ClockSnapshot, generation: Generation, frames: FrameScheduler) -> Time? {
        let latency = latency.value
        let media = snapshot.anchor.media(at: now.advanced(by: latency))
        let rate = mediaPerRefresh / grid.period
        // Written since the snapshot: publishing the lock would only make audio follow for nothing.
        guard clock.currentVersion == snapshot.version else { return nil }
        serial &+= 1
        // Before the lock is published, so a reader that sees it locked sees them.
        shared.statistics.vsyncsPerFrameBits.store((Double(cadence?.refreshes ?? 0) / Double(cadence?.frames ?? 1)).bitPattern, ordering: .relaxed)
        shared.statistics.videoSpeedBits.store(measuredSpeed.bitPattern, ordering: .relaxed)
        // Before the write: audio that reads the lock after it follows instead of steering.
        publish(generation: generation, armed: true, locked: true)
        guard let version = sync.displayLocked(rate: rate, since: snapshot.version) else {
            publish(generation: generation, armed: true)
            resetStatistics()
            return nil
        }
        let origin = Double(media)
        lattice = Lattice(
            generation: generation, origin: grid.index, media: origin, bias: bias(from: origin, frames: frames, generation: generation),
            latency: latency, version: version, rate: rate, since: now, time: now, current: origin
        )
        return Time(threshold: media &+ Int64(lattice?.bias ?? 0), media: media)
    }

    /// The selection bias: frame boundaries fall midway between slots (with q frames per p refreshes, frame phases repeat
    /// every V/q), and among those the one that centres the A/V offset for the callback rate.
    private func bias(from origin: Double, frames: FrameScheduler, generation: Generation) -> Double {
        let next = frames.queue.peek().flatMap { $0.generation == generation.rawValue ? $0.pts.nanoseconds : nil }
        let phase = Double(next ?? frames.currentPTS) - origin
        let period = mediaPerRefresh / Double(cadence?.frames ?? 1)
        var bias = phase - period / 2
        bias -= (bias / period).rounded(.down) * period
        return centred(bias, period: period, clockOffset: 0)
    }

    /// `bias` moved by whole periods into the range that centres the A/V offset at `callbackSlots` slots per callback,
    /// the clock `clockOffset` ahead of the lattice.
    private func centred(_ bias: Double, period: Double, clockOffset: Double) -> Double {
        let low = clockOffset + Double(callbackSlots) * mediaPerRefresh / 2 - period / 2
        return bias + ((low - bias) / period).rounded(.up) * period
    }

    private func tick(at now: HostTime, snapshot: ClockSnapshot, step: RefreshGrid.Step, frames: FrameScheduler) -> Time? {
        guard var lattice else { return nil }
        var media = lattice.media + Double(grid.index - lattice.origin) * mediaPerRefresh
        guard step.isOnGrid else {
            // `now` is not the slot's time, so neither the error nor a slip can be told from it.
            lattice.current = media
            self.lattice = lattice
            return Time(threshold: Int64(media + lattice.bias), media: snapshot.anchor.media(at: now.advanced(by: lattice.latency)))
        }
        let nominal = mediaPerRefresh / grid.period
        let latencyChange = lattice.followLatency(latency.value, at: now)
        let clockMedia = snapshot.anchor.media(at: now.advanced(by: lattice.latency))
        var error = media - Double(clockMedia)
        let predicted = lattice.error + (nominal - lattice.rate) * Double(now.nanoseconds(since: lattice.time))
            - lattice.rate * Double(latencyChange)
        if step == .gap || abs(error - predicted) > mediaPerRefresh / 4 {
            // The grid moved against the clock (the link restarted at another phase, or a long gap): the lattice starts
            // again from the clock, never the reverse.
            if step != .gap { shared.statistics.displaySyncSlips.wrappingAdd(1, ordering: .relaxed) }
            grid.restartFit()
            media = Double(clockMedia)
            error = 0
            lattice.origin = grid.index
            lattice.media = media
            lattice.bias = bias(from: media, frames: frames, generation: lattice.generation)
            lattice.offset = nil
            lattice.firstShown = nil
        }
        let elapsed = now.nanoseconds(since: lattice.time)
        lattice.error = error
        lattice.time = now
        lattice.current = media

        let rate = nominal * (1 + lattice.slew(toward: error + (lattice.offset ?? 0), elapsed: elapsed))
        if abs(rate - lattice.rate) >= nominal * Self.rateStep * 0.9 {
            if let version = sync.displayTick(rate: rate, since: lattice.version) {
                lattice.version = version
                lattice.rate = rate
            } else if clock.currentVersion != lattice.version {
                self.lattice = lattice
                unlock(takeAudioFault() ? .fault : .soft)
                return nil
            }
            // Otherwise another writer only held the writer flag: nothing was written, so the next vsync tries again.
        }
        if faultLevel > 0, now.nanoseconds(since: lattice.since) >= Self.backoffReset { faultLevel = 0 }
        self.lattice = lattice
        shared.statistics.videoSpeedBits.store(measuredSpeed.bitPattern, ordering: .relaxed)
        return Time(threshold: Int64(media + lattice.bias), media: clockMedia)
    }

    /// Why the lock must end now, or `nil`.
    private func leaveReason(version: ClockVersion, generation: Generation) -> Leave? {
        guard let lattice, let cadence else { return .condition }
        if takeAudioFault() { return .fault }
        // Anything else that wrote the clock (pause, seek, rate change) took it over.
        if lattice.generation != generation || version != lattice.version || !shared.isPlaying
            || shared.videoDrained.isSet(for: generation) {
            return .soft
        }
        if cadence.rate != shared.rate || shared.audioPassthrough.load(ordering: .relaxed)
            || grid.irregularCount > Self.maximumIrregular || abs(measuredSpeed - 1) > Self.leaveBand {
            return .condition
        }
        return nil
    }

    /// Whether the Audio render thread faulted, or its drift correction gave up, since the last call.
    private func takeAudioFault() -> Bool {
        let faults = shared.displaySyncFaults.load(ordering: .acquiring)
        let limits = shared.displaySyncDriftLimits.load(ordering: .acquiring)
        defer {
            seenFaults = faults
            seenDriftLimits = limits
        }
        return faults != seenFaults || limits != seenDriftLimits
    }

    private func unlock(_ reason: Leave) {
        if let lattice {
            self.lattice = nil
            // Before the write: audio that reads the lock after it steers again.
            publish(generation: published.generation, armed: cadence != nil)
            resetStatistics()
            sync.displayUnlocked(generation: lattice.generation, since: lattice.version)
        }
        switch reason {
        case .soft: break
        case .condition:
            holdStart = nil
            holdSatisfied = false
        case .fault: penalize()
        }
    }

    /// After the unlock is published: a reader that saw the lock just before reads 0 refreshes per frame as `nil`.
    private func resetStatistics() {
        shared.statistics.vsyncsPerFrameBits.store(0, ordering: .relaxed)
        shared.statistics.videoSpeedBits.store(1.0.bitPattern, ordering: .relaxed)
    }

    private func penalize() {
        faultLevel += 1
        holdStart = nil
        holdSatisfied = false
    }

    /// The callback rate changed (24 ↔ 120 Hz): moves the bias by whole frame periods to centre the A/V offset again.
    private func followCallbackRate(_ step: RefreshGrid.Step) {
        guard case .advanced(let slots) = step else { return }
        slotRun = slots == slotRun.slots ? (slots, slotRun.count + 1) : (slots, 1)
        guard slotRun.count >= Self.callbackRun, slots != callbackSlots else { return }
        callbackSlots = slots
        guard var lattice else { return }
        lattice.bias = centred(lattice.bias, period: mediaPerRefresh / Double(cadence?.frames ?? 1), clockOffset: -lattice.error)
        lattice.firstShown = nil
        lattice.offset = nil
        self.lattice = lattice
    }

    private func publish(generation: Generation, armed: Bool, locked: Bool = false) {
        let lock = DisplayLock(generation: generation, serial: serial, isArmed: armed, isLocked: locked)
        guard lock != published else { return }
        published = lock
        shared.publishDisplayLock(lock)
    }
}

extension DisplaySync {
    fileprivate enum Leave {
        /// The control plane wrote the clock (pause, seek, rate) or the generation ended; locks again at once.
        case soft
        /// A condition failed; the hold starts over.
        case condition
        /// The Audio render thread faulted, or its drift correction stayed at the limit; the hold backs off.
        case fault
    }

    /// The lock: slot `origin` shows `media`; its clock writes follow `version`.
    fileprivate struct Lattice {
        let generation: Generation
        var origin: Int64
        var media: Double
        var bias: Double
        var latency: Int64
        /// Since when the estimate is `latencyStep` away from `latency`.
        var latencyAwaySince: HostTime?
        /// Until when `latency` follows the estimate.
        var latencyFollowsUntil: HostTime?
        var version: ClockVersion
        /// Rate last written.
        var rate: Double
        let since: HostTime
        /// Lattice minus clock at the last vsync, and that vsync's presentation time.
        var error: Double = 0
        var time: HostTime
        /// The lattice media of the last vsync.
        var current: Double
        /// Where the clock should be against the lattice so the A/V offset is centred; `nil` until measured.
        var offset: Double?
        var filtered: Double = 0
        var settled = true
        var catchingUp = false
        /// The slew last returned.
        var slewed: Double = 0
        /// The lattice media and PTS of the frame on screen when it was first chosen.
        var firstShown: (lattice: Double, pts: Int64)?

        /// Takes the latency `estimate` once it stayed `latencyStep` from `latency`, and follows it while it settles;
        /// returns how much `latency` changed. The clock slews to it like any other error.
        mutating func followLatency(_ estimate: Int64, at now: HostTime) -> Int64 {
            if latencyFollowsUntil == nil {
                guard abs(estimate - latency) >= DisplaySync.latencyStep else {
                    latencyAwaySince = nil
                    return 0
                }
                let since = latencyAwaySince ?? now
                latencyAwaySince = since
                guard now.nanoseconds(since: since) >= DisplaySync.latencyPersistence else { return 0 }
                latencyAwaySince = nil
                latencyFollowsUntil = now.advanced(by: DisplaySync.latencyFollowTime)
            }
            guard let until = latencyFollowsUntil else { return 0 }
            let change = estimate - latency
            latency = estimate
            if now >= until { latencyFollowsUntil = nil }
            return change
        }

        /// The rate's deviation from the measured refresh rate's that closes `error` (nanoseconds the clock is behind),
        /// `elapsed` nanoseconds after the last: proportional, at most `maximumSlew` or `maximumCatchUpSlew`, in steps of
        /// `rateStep`, 0 once settled, and moving by at most `slewChangePerSecond`.
        mutating func slew(toward error: Double, elapsed: Int64) -> Double {
            filtered += (error - filtered) / 8
            let magnitude = abs(filtered)
            if settled ? magnitude > DisplaySync.unsettleError : magnitude < DisplaySync.settleError { settled.toggle() }
            if catchingUp ? magnitude < DisplaySync.catchUpEnd : magnitude > DisplaySync.catchUpStart { catchingUp.toggle() }
            var target = 0.0
            if !settled {
                let limit = catchingUp ? DisplaySync.maximumCatchUpSlew : DisplaySync.maximumSlew
                target = (min(max(filtered / DisplaySync.slewTime, -limit), limit) / DisplaySync.rateStep).rounded() * DisplaySync.rateStep
            }
            let change = DisplaySync.slewChangePerSecond * Double(elapsed) / 1e9
            slewed += min(max(target - slewed, -change), change)
            return slewed
        }
    }
}

/// Slots of the display's top refresh rate, counted from vsync presentation times: the period starts at 1 / R and is
/// refined by an exponentially weighted least-squares fit of presentation time over slot. Allocation-free.
struct RefreshGrid {
    enum Step: Equatable {
        case first
        /// On the grid, `slots` after the last.
        case advanced(slots: Int64)
        /// Off the grid by more than a quarter period, nearest `slots` after the last.
        case irregular(slots: Int64)
        /// Within half a period of the last slot: irregular, no advance.
        case sameSlot
        /// Longer than `DisplaySync.gap` since the last.
        case gap

        /// `now` is a slot's time.
        var isOnGrid: Bool {
            switch self {
            case .first, .advanced, .gap: true
            case .irregular, .sameSlot: false
            }
        }
    }

    /// Host nanoseconds per refresh.
    private(set) var period: Double
    /// The last slot.
    private(set) var index: Int64 = 0
    private var slotTime: HostTime?
    private var start = HostTime(nanoseconds: 0)
    private var intervals = 0
    /// One bit per interval, newest lowest: irregular.
    private var irregular: UInt64 = 0
    // The fit, relative to the first slot's time: weight, means, and (co)variances.
    private var weight = 0.0
    private var meanSlot = 0.0
    private var meanTime = 0.0
    private var slotVariance = 0.0
    private var covariance = 0.0

    /// About 8.5 s of 120 Hz callbacks, 43 s of 24 Hz ones.
    private static let decay = 1 - 1.0 / 1024
    static let convergedIntervals = 16
    static let convergedTime: Int64 = 1_000_000_000

    init(refreshRate: Double = 60) {
        period = 1e9 / max(refreshRate, 1)
    }

    /// At least a second of at least `convergedIntervals` regular intervals.
    var isConverged: Bool {
        guard let slotTime else { return false }
        return intervals >= Self.convergedIntervals && slotTime.nanoseconds(since: start) >= Self.convergedTime
    }

    /// Irregular intervals among the last 64.
    var irregularCount: Int { irregular.nonzeroBitCount }

    /// A vsync presented at `time`. After a gap (vsync stopped while paused, or stalled), keeps the fit while `locked`
    /// (the lattice re-derives the slot count) or while converged and still on the grid, else starts over.
    mutating func add(_ time: HostTime, locked: Bool) -> Step {
        guard let last = slotTime else {
            begin(at: time)
            return .first
        }
        let delta = time.nanoseconds(since: last)
        if delta > DisplaySync.gap {
            let slots = (Double(delta) / period).rounded()
            guard locked || (isConverged && abs(Double(delta) - slots * period) <= period / 4) else {
                begin(at: time)
                return .gap
            }
            index += Int64(slots)
            slotTime = time
            return .gap
        }
        let slots = Int64((Double(delta) / period).rounded())
        let isIrregular = slots <= 0 || abs(Double(delta) - Double(slots) * period) > period / 4
        irregular = irregular << 1 | (isIrregular ? 1 : 0)
        guard slots > 0 else { return .sameSlot }
        index += slots
        slotTime = time
        guard !isIrregular else { return .irregular(slots: slots) }
        fit(time)
        return .advanced(slots: slots)
    }

    /// The grid moved: fits the period from the last slot on, keeping the slots and, until it converges again, the
    /// period.
    mutating func restartFit() {
        guard let slotTime else { return }
        weight = 0
        meanSlot = 0
        meanTime = 0
        slotVariance = 0
        covariance = 0
        intervals = 0
        start = slotTime
        fit(slotTime)
    }

    private mutating func begin(at time: HostTime) {
        let period = period
        self = RefreshGrid()
        self.period = period
        slotTime = time
        start = time
        fit(time)
    }

    /// Adds slot `index` at `time` to the fit (weighted Welford), and refines `period` from it.
    private mutating func fit(_ time: HostTime) {
        let slot = Double(index)
        let elapsed = Double(time.nanoseconds(since: start))
        weight = weight * Self.decay + 1
        let slotDelta = slot - meanSlot
        meanSlot += slotDelta / weight
        meanTime += (elapsed - meanTime) / weight
        slotVariance = slotVariance * Self.decay + slotDelta * (slot - meanSlot)
        covariance = covariance * Self.decay + slotDelta * (elapsed - meanTime)
        if weight > 1 { intervals += 1 }
        if intervals >= Self.convergedIntervals, slotVariance > 0 { period = covariance / slotVariance }
    }
}
