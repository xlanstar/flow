// Control bar and pointer auto-hide. Only pointer, keyboard, and playback state changes cause work;
// nothing is scheduled while paused (PERF-04).
extension PlayerModel {
    /// Whether the controls hide after `hideDelay` without activity.
    public var autoHides: Bool {
        hasMedia && !isPaused && !isScrubbing && !isHoveringControls && !isMovingControlBar && !keepsControlsVisible
            && !isShowingAdjustments
    }

    /// Header, window buttons, and pointer shown: with the controls, or always without media.
    public var headerVisible: Bool { controlsVisible || !hasMedia }

    /// Identity for `.task(id:)`: media waits for its control bar.
    var controlBarPending: Bool { hasMedia && !controlBarReady }

    /// Builds the control bar if the first `playbackRestart` is late, so a stalled start still gets its controls.
    /// Run from `.task(id: controlBarPending)`. `wait` is the delay; tests replace it to act while it waits.
    func runControlBarFallback(
        wait: () async -> Void = { try? await Task.sleep(for: PlayerDesign.controlBarFallbackDelay) }
    ) async {
        guard controlBarPending else { return }
        await wait()
        guard !Task.isCancelled, controlBarPending else { return }
        controlBarReady = true
    }

    /// Identity for `.task(id:)`: the hide timer runs only while this is `true`.
    public var hideTimerArmed: Bool { controlsVisible && autoHides }

    /// Pointer movement, focus change, or a shortcut: show the controls and restart the hide delay.
    public func noteActivity() {
        // Not observed: pointer movement alone must not invalidate any view.
        lastActivity = .now
        if !controlsVisible { controlsVisible = true }
    }

    /// The pointer left the player.
    public func pointerExited() {
        if autoHides { controlsVisible = false }
    }

    /// Hides the controls once `hideDelay` passes without activity. Run from `.task(id: hideTimerArmed)`.
    public func runHideTimer() async {
        guard hideTimerArmed else { return }
        // Arming counts as activity, so starting playback from the keyboard does not hide the controls at once.
        lastActivity = .now
        while hideTimerArmed, !Task.isCancelled {
            let deadline = lastActivity.advanced(by: hideDelay)
            guard ContinuousClock.now < deadline else {
                controlsVisible = false
                return
            }
            try? await Task.sleep(until: deadline, tolerance: PlayerDesign.controlsHideTolerance)
        }
    }
}
