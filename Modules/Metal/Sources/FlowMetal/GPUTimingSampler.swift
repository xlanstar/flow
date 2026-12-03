import FlowMedia
import Synchronization

/// Which of a `FrameSubmitter`'s commits carry a commit feedback handler, the only source of GPU time and GPU errors
/// (docs/architecture/rendering.md#displayruntime). A handler costs the Render thread 5 allocations per commit, so a frame
/// is measured only when something needs it: a presenter that reports presentation from completions, a reader of
/// `DisplayConnection.statistics`, a failing GPU, or else one frame in `interval`.
///
/// Lock-free: `measure` on the Render thread, `recordCompletion` on Metal feedback threads, `recordRead` on any thread.
final class GPUTimingSampler: Sendable {
    /// Frames per measured one while nothing needs every frame; a GPU error that persists shows within it.
    static let interval: UInt64 = 16
    /// Every frame is measured this long after a statistics read: longer than a polling reader's interval (the statistics
    /// OSD reads every 1 s), so the frames between two of its reads are all measured.
    static let readWindowNanoseconds: UInt64 = 2_000_000_000

    /// The presenter reports presentation from every completion (`MetalPresenter.frameCompletion`).
    let measuresEveryFrame: Bool
    private let clock = SystemHostClock()
    /// Host time in nanoseconds until which every frame is measured.
    private let readUntil = Atomic<UInt64>(0)
    /// The latest measured frame failed: every frame is measured until one succeeds, so a persisting error counts in
    /// each frame.
    private let failing = Atomic<Bool>(false)

    init(measuresEveryFrame: Bool) {
        self.measuresEveryFrame = measuresEveryFrame
    }

    // Relaxed: the flags order nothing, and a frame measured late or extra is harmless.

    /// Any thread, on each read of the statistics.
    func recordRead() {
        recordRead(at: clock.now())
    }

    func recordRead(at now: HostTime) {
        readUntil.store(now.nanoseconds + Self.readWindowNanoseconds, ordering: .relaxed)
    }

    /// Render thread, once per commit of event value `frame`: whether the commit carries the feedback handler.
    func measure(frame: UInt64) -> Bool {
        measure(frame: frame) { clock.now() }
    }

    /// `now` is read only when the cheaper checks do not decide.
    func measure(frame: UInt64, now: () -> HostTime) -> Bool {
        measuresEveryFrame || frame % Self.interval == 0 || failing.load(ordering: .relaxed)
            || now().nanoseconds < readUntil.load(ordering: .relaxed)
    }

    /// Render thread, for a plan with nodes (`DisplayPassTimer`): whether the commit of event value `frame` also times
    /// each pass. One frame in `interval`, the one measured anyway, so a node running too long shows unread; every
    /// frame while the statistics are read or while a pass is `overrunning`.
    func timesPasses(frame: UInt64, overrunning: Bool) -> Bool {
        timesPasses(frame: frame, overrunning: overrunning) { clock.now() }
    }

    func timesPasses(frame: UInt64, overrunning: Bool, now: () -> HostTime) -> Bool {
        frame % Self.interval == 0 || overrunning || now().nanoseconds < readUntil.load(ordering: .relaxed)
    }

    /// Metal feedback thread, in each measured frame's handler.
    func recordCompletion(failed: Bool) {
        failing.store(failed, ordering: .relaxed)
    }
}
