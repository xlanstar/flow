import FlowModuleAPI
public import FlowPlayerAPI
import Synchronization

/// Engine counters behind `PlayerStatistics.playback`; relaxed atomics, safe from any thread.
@_spi(Benchmark) public final class PlaybackStatistics: Sendable {
    let framesRendered = Atomic<UInt64>(0)
    let framesDropped = Atomic<UInt64>(0)
    let framesHidden = Atomic<UInt64>(0)
    let framesOverflowed = Atomic<UInt64>(0)
    let framesPresented = Atomic<UInt64>(0)
    let framesLate = Atomic<UInt64>(0)
    let audioUnderruns = Atomic<UInt64>(0)
    let audioOverflowFrames = Atomic<UInt64>(0)
    /// Render thread, while display-resample is locked. Clock speed over the nominal rate, measured (`Double` bits).
    let videoSpeedBits = Atomic<UInt64>(1.0.bitPattern)
    /// Render thread, while display-resample is locked. Refreshes per frame (`Double` bits).
    let vsyncsPerFrameBits = Atomic<UInt64>(0)
    /// Audio render thread, while following the display. Source frames per output frame (`Double` bits).
    let audioSpeedBits = Atomic<UInt64>(1.0.bitPattern)
    /// Render thread. Times the refresh lattice was re-derived from the clock.
    let displaySyncSlips = Atomic<UInt64>(0)
    /// Read, never written: frame selection owns the estimate.
    private let latency: PresentationLatencyEstimator?

    public init() {
        latency = nil
    }

    init(presentationLatency: PresentationLatencyEstimator) {
        latency = presentationLatency
    }

    public func snapshot() -> PlayerStatistics.Playback {
        PlayerStatistics.Playback(
            framesRendered: framesRendered.load(ordering: .relaxed),
            framesDropped: framesDropped.load(ordering: .relaxed),
            framesHidden: framesHidden.load(ordering: .relaxed),
            framesOverflowed: framesOverflowed.load(ordering: .relaxed),
            framesPresented: framesPresented.load(ordering: .relaxed),
            framesLate: framesLate.load(ordering: .relaxed),
            audioUnderruns: audioUnderruns.load(ordering: .relaxed),
            audioOverflowFrames: audioOverflowFrames.load(ordering: .relaxed),
            presentationLatency: latency?.value ?? 0
        )
    }

    /// `PlayerStatistics.sync` from display-resample's state `display`; `audio` without one, as nothing is loaded.
    func sync(_ display: DisplaySyncStatistics?) -> PlayerStatistics.Sync {
        guard let display else { return PlayerStatistics.Sync(slips: displaySyncSlips.load(ordering: .relaxed)) }
        return PlayerStatistics.Sync(
            mode: display.isLocked ? .displayResample : .audio,
            videoSpeed: display.videoSpeed,
            audioSpeed: display.audioSpeed,
            vsyncsPerFrame: display.vsyncsPerFrame,
            slips: display.slips
        )
    }
}

extension PlayerStatistics.Output {
    init(_ plan: DisplayPlan, toneMapper: String?) {
        self.init(
            size: plan.output.size,
            pixelFormat: plan.output.pixelFormat.rawValue,
            color: plan.output.color,
            sourceColor: plan.source.color,
            toneMapper: toneMapper
        )
    }
}
