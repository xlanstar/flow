import FlowModuleAPI

/// The Audio render thread's half of display-resample (docs/architecture/engine.md#clock-and-av-sync): while the display
/// drives the clock, audio follows it through `PCMResampler` at the clock's speed over the playback rate, corrected for
/// the output device's drift, and never writes the clock unless it faults.
///
/// While the display only has a cadence, audio passes through the resampler directly, so its history is ready to enter.
/// Positions count source frames since the last flush; `segments` maps them to media. Audio render thread only;
/// allocation-free after `init`.
final class DisplayFollower {
    /// An error over this faults: following failed, so audio steers the clock again.
    static let maximumError: Int64 = 20_000_000
    /// Drift correction takes this long to close an error, at most `maximumDrift`.
    static let driftTime = 4e9
    static let maximumDrift = 1e-3
    /// Drift correction at its limit this long leaves, without a fault.
    static let driftLimitTime = 10.0

    let resampler: PCMResampler
    /// Where runs of source frames start in media.
    private(set) var segments: PCMSegments
    /// Pulls go through `resampler`: the display has a cadence, or the resampler still plays what it pulled.
    private(set) var isActive = false
    /// The lock left after a fault or the drift limit; followed again only once the Render thread locks anew.
    var leftSerial: UInt32?
    /// Following in the last callback.
    private(set) var isFollowing = false
    /// The clock's error against the audio heard while following (nanoseconds), smoothed.
    private(set) var error = 0.0
    /// The last error, unsmoothed.
    private(set) var lastError: Int64 = 0
    private var saturatedFrames = 0
    private let driftLimitFrames: Int

    init(format: PCMFormat) {
        resampler = PCMResampler(channelCount: format.channelCount)
        segments = PCMSegments(sampleRate: format.sampleRate)
        driftLimitFrames = Int(Self.driftLimitTime * Double(format.sampleRate))
    }

    /// Starts passing pulls through the resampler, from a clean state.
    func activate() {
        guard !isActive else { return }
        flush()
        isActive = true
    }

    /// The resampler has nothing left of its own and the display no cadence: pulls go direct again.
    func deactivate() {
        if resampler.isDirect { isActive = false }
    }

    /// A new generation, resume point, or output flush: what was pulled no longer plays.
    func flush() {
        resampler.flush()
        segments.reset()
        stopFollowing()
    }

    /// Source frames from `frame` on start at `media`.
    @inline(__always)
    func record(media: Int64, at frame: Int) {
        segments.record(media: media, at: frame)
    }

    @inline(__always)
    func didPull(_ frames: Int) {
        segments.pulled += frames
    }

    /// The resampler has the history it needs to enter.
    var canEnter: Bool { resampler.position >= Double(PCMResampler.historyFrames) }

    enum Step: Equatable {
        /// Resample at this ratio.
        case follow(Double)
        /// The clock's speed is outside the resampler's band (a rate change in progress): leave without a fault.
        case outOfBand
        /// Drift correction stayed at its limit for `driftLimitTime`: leave without a fault.
        case driftLimit
    }

    /// One callback of `frames` frames following, the audio heard `error` nanoseconds ahead of the clock running at
    /// `speed` times the playback rate.
    func follow(speed: Double, error heard: Int64, frames: Int) -> Step {
        lastError = heard
        error = isFollowing ? error + (Double(heard) - error) / 8 : Double(heard)
        isFollowing = true
        let correction = -error / Self.driftTime
        let drift = min(max(correction, -Self.maximumDrift), Self.maximumDrift)
        saturatedFrames = drift == correction ? 0 : saturatedFrames + frames
        if saturatedFrames >= driftLimitFrames { return .driftLimit }
        let ratio = speed * (1 + drift)
        guard abs(ratio - 1) <= PCMResampler.maximumDeviation else { return .outOfBand }
        return .follow(ratio)
    }

    func stopFollowing() {
        isFollowing = false
        error = 0
        saturatedFrames = 0
    }
}

/// Where runs of source frames start in media, numbered as `PCMResampler` numbers them since its last flush, so media is
/// known at any fractional position. A fixed ring of `capacity` runs; older runs are forgotten.
struct PCMSegments {
    static let capacity = 16

    /// Source frames pulled since the last reset.
    var pulled = 0
    private var frames = InlineArray<16, Int>(repeating: 0)
    private var media = InlineArray<16, Int64>(repeating: 0)
    private var count = 0
    private var newest = 0
    private let nanosecondsPerFrame: Double

    init(sampleRate: Int) {
        nanosecondsPerFrame = 1e9 / Double(sampleRate)
    }

    mutating func reset() {
        pulled = 0
        count = 0
    }

    /// Frames from `frame` on start at `media`; continues the newest run if it lands there.
    @inline(__always)
    mutating func record(media start: Int64, at frame: Int) {
        if count > 0 {
            let expected = media[newest] + Int64((Double(frame - frames[newest]) * nanosecondsPerFrame).rounded())
            if abs(Double(start - expected)) < nanosecondsPerFrame { return }
            newest = (newest + 1) % Self.capacity
        }
        frames[newest] = frame
        media[newest] = start
        count = min(count + 1, Self.capacity)
    }

    /// Media at source `position`; `nil` if its run was forgotten or not pulled yet.
    func media(at position: Double) -> Int64? {
        var index = newest
        for _ in 0..<count {
            if Double(frames[index]) <= position {
                return media[index] + Int64(((position - Double(frames[index])) * nanosecondsPerFrame).rounded(.down))
            }
            index = (index + Self.capacity - 1) % Self.capacity
        }
        return nil
    }
}
