import FlowDiagnostics
import FlowMedia
import FlowPlayerAPI
import os

/// Polls the loaded pipeline's progress on the control plane (docs/architecture/engine.md#thread-model): `RestartTracker`
/// decides when a load or seek restarts playback, whose signpost interval stays open until then, and when playback ends.
/// Observers get each poll's events; the session handles the restart and the end, and publishes the position.
@MainActor
final class PlaybackMonitor {
    /// What a poll looks at.
    struct Subject {
        var pipeline: MediaPipeline
        var machine: PlaybackStateMachine
        /// A display pipeline draws the frames.
        var displaying: Bool
        /// Forward frame steps wait for the Render thread (docs/architecture/engine.md#frame-stepping).
        var stepping = false
    }

    /// What a poll found. A plain struct: passing `RestartTracker.Events` to observers would keep its `OptionSet`
    /// conformance in the binary.
    struct Poll {
        /// The pending load or seek restarted playback.
        var restarted: Bool
        /// Playing with nothing pending, every track has played out.
        var ended: Bool
        /// Seconds waited since the poll before.
        var interval: Double
    }

    private let configuration: EngineConfiguration
    private let hostClock: any HostClock
    /// What to poll; `nil` without media.
    var subject: @MainActor () -> Subject? = { nil }
    private var tracker: RestartTracker
    /// Open `load` or `seek` signpost interval, ended at the restart.
    private var interval: (name: StaticString, state: OSSignpostIntervalState)?
    private var task: Task<Void, Never>?
    /// A frame step was requested or the last poll found steps waiting, so the next one publishes the position after the
    /// last of them.
    private var stepping = false
    private var observers: [@MainActor (Poll) -> Void] = []

    init(configuration: EngineConfiguration, hostClock: any HostClock) {
        self.configuration = configuration
        self.hostClock = hostClock
        tracker = RestartTracker(displayWaitLimit: configuration.displayWaitLimit)
    }

    /// Called after each poll, in the order added.
    func observe(_ observer: @escaping @MainActor (Poll) -> Void) {
        observers.append(observer)
    }

    /// Opens signpost interval `name` (`load` or `seek`), ended at the restart or by `cancel()`.
    func beginInterval(_ name: StaticString) {
        endInterval()
        interval = (name, FlowSignpost.beginControl(name))
    }

    /// A load or seek started a generation: polls until it restarts playback.
    func beginRestart() {
        tracker.begin()
        ensurePolling()
    }

    /// A new generation decodes again from the position, without a load or seek; a pending restart waits for it.
    func generationChanged() {
        if tracker.isPending { tracker.begin() }
        ensurePolling()
    }

    /// Call before requesting a forward frame step: polls until the steps are done, then publishes the position, also if
    /// the Render thread takes the step before a poll finds it waiting.
    func frameStepRequested() {
        stepping = true
        ensurePolling()
    }

    /// The media was unloaded, or a load is about to be.
    func cancel() {
        task?.cancel()
        task = nil
        tracker.cancel()
        stepping = false
        endInterval()
    }

    /// Polls only while a restart is pending, frame steps wait, or playing; idle when paused (PERF-04). Call when any may
    /// have started. Waits on `hostClock`, so a virtual clock drives the polls in tests.
    func ensurePolling() {
        guard task == nil, pollInterval != nil else { return }
        task = Task { [weak self] in
            while let self, let interval = pollInterval {
                try? await hostClock.sleep(until: hostClock.now().advanced(by: Int64(interval * 1e9)))
                guard !Task.isCancelled else { return }
                poll(after: interval)
            }
            self?.task = nil
        }
    }

    private var pollInterval: Double? {
        guard let subject = subject() else { return nil }
        if tracker.isPending || stepping || subject.stepping { return configuration.startupPollInterval }
        return subject.machine.state == .playing ? configuration.positionInterval : nil
    }

    private func poll(after interval: Double) {
        guard let subject = subject() else { return }
        // Before the observers read the position: a step done after this read gets one more poll.
        stepping = subject.stepping
        let pipeline = subject.pipeline
        let running = subject.machine.isRunning
        let events = tracker.update(pipeline.progress(), at: hostClock.now(), running: running, displaying: subject.displaying)
        let poll = Poll(restarted: events.contains(.restarted), ended: events.contains(.ended), interval: interval)
        if poll.restarted { endInterval() }
        for observer in observers { observer(poll) }
    }

    private func endInterval() {
        guard let (name, state) = interval else { return }
        FlowSignpost.endControl(name, state)
        interval = nil
    }
}
