import CoreFoundation
import FlowMedia
import FlowModuleAPI

/// Starts and stops the presenter's vsync, and the fallback timer that fires only while vsync stalls (a throttled display
/// link, e.g. an occluded window), so `RenderLoop.catchUp` consumes due frames. Render thread only.
final class VSyncControl {
    private let presenter: any Presenter
    /// Every deadline is a `HostTime` on it, converted only to set the run loop timer.
    let hostClock: any HostClock
    /// Nanoseconds without vsync after which the fallback fires.
    private(set) var stallInterval: Int64
    private(set) var isActive = false
    private var fallback: CFRunLoopTimer?
    /// When the fallback fires next; `nil` while disarmed.
    private(set) var fallbackDeadline: HostTime?

    init(presenter: any Presenter, hostClock: any HostClock, stallInterval: Int64) {
        self.presenter = presenter
        self.hostClock = hostClock
        self.stallInterval = stallInterval
    }

    /// Starts vsync if stopped and arms the fallback.
    func activate(_ loop: RenderLoop) {
        if !isActive {
            isActive = true
            presenter.startVSync()
        }
        armFallback(loop)
    }

    /// Arms the fallback unless it is, made on first use to call `loop.catchUp()`.
    private func armFallback(_ loop: RenderLoop) {
        let now = hostClock.now()
        let deadline = now.advanced(by: stallInterval)
        if let fallback {
            guard fallbackDeadline == nil else { return }
            CFRunLoopTimerSetNextFireDate(fallback, Self.fireDate(deadline, now: now))
        } else {
            let interval = Double(stallInterval) / 1e9
            let timer = CFRunLoopTimerCreateWithHandler(nil, Self.fireDate(deadline, now: now), interval, 0, 0) { [weak loop] _ in
                loop?.catchUp()
            }
            CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, .defaultMode)
            fallback = timer
        }
        fallbackDeadline = deadline
    }

    /// The video's frame rate changed. The fallback repeats at the interval it was made with, so it is made again, armed
    /// from now if it was.
    func setStallInterval(_ interval: Int64, loop: RenderLoop) {
        guard interval != stallInterval else { return }
        stallInterval = interval
        guard let fallback else { return }
        CFRunLoopTimerInvalidate(fallback)
        self.fallback = nil
        guard fallbackDeadline != nil else { return }
        fallbackDeadline = nil
        armFallback(loop)
    }

    func deactivate() {
        disarmFallback()
        guard isActive else { return }
        isActive = false
        presenter.stopVSync()
    }

    /// Before the loop is released: stops vsync and removes the fallback from the run loop.
    func invalidate() {
        deactivate()
        if let fallback { CFRunLoopTimerInvalidate(fallback) }
        fallback = nil
    }

    /// Vsync arrived: pushes the fallback out. Moves the timer at most twice per `stallInterval`.
    @inline(__always)
    func deferFallback() {
        guard let fallback, let deadline = fallbackDeadline else { return }
        let now = hostClock.now()
        guard deadline.nanoseconds(since: now) < stallInterval / 2 else { return }
        let next = now.advanced(by: stallInterval)
        fallbackDeadline = next
        CFRunLoopTimerSetNextFireDate(fallback, Self.fireDate(next, now: now))
    }

    /// The fallback fired at `now`; it repeats every `stallInterval`.
    func fallbackFired(at now: HostTime) {
        fallbackDeadline = now.advanced(by: stallInterval)
    }

    func disarmFallback() {
        guard let fallback, fallbackDeadline != nil else { return }
        fallbackDeadline = nil
        // Far future: a disarmed timer never wakes the thread (PERF-04).
        CFRunLoopTimerSetNextFireDate(fallback, CFAbsoluteTimeGetCurrent() + 1e9)
    }

    /// The run loop timer's `CFAbsoluteTime` for `deadline`, `now` being the current host time.
    private static func fireDate(_ deadline: HostTime, now: HostTime) -> CFAbsoluteTime {
        CFAbsoluteTimeGetCurrent() + Double(deadline.nanoseconds(since: now)) / 1e9
    }
}
