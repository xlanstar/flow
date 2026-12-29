import FlowPlayerAPI

/// Inputs to the state machine.
enum PlaybackTransition: Sendable {
    case load
    case loaded
    /// Also while seeking: the seek then completes in `.playing`.
    case play
    /// Also while seeking: a seek that was to complete in `.playing` completes in `.paused`.
    case pause
    /// `paused` is `playback.paused`; it decides the state the seek completes in.
    case seek(paused: Bool)
    case seekCompleted
    case reachEnd
    case fail
    case stop
}

/// Pure transition table (docs/architecture/engine.md#state-machine-and-seeking):
/// `idle → loading → ready → playing ⇄ paused`, `ready → paused`, `playing → ended`,
/// `{ready, playing, paused, ended, seeking} → seeking → {ready, playing, paused}`,
/// any → `loading` (load) or `idle` (stop), any but `idle` → `error` (fail).
struct PlaybackStateMachine: Sendable {
    enum Phase: Sendable, Equatable {
        case idle, loading, ready, playing, paused, ended, error
        /// Completes in `resume`: `.ready`, `.playing`, or `.paused`.
        case seeking(resume: PlaybackState)
    }

    private(set) var phase: Phase

    init(_ phase: Phase = .idle) {
        self.phase = phase
    }

    /// `playback.state`.
    var state: PlaybackState {
        switch phase {
        case .idle: .idle
        case .loading: .loading
        case .ready: .ready
        case .playing: .playing
        case .paused: .paused
        case .ended: .ended
        case .error: .error
        case .seeking: .seeking
        }
    }

    /// Playback should run: playing, or seeking to play.
    var isRunning: Bool {
        phase == .playing || phase == .seeking(resume: .playing)
    }

    /// Next phase, or `nil` if `transition` is not allowed from the current one.
    func next(_ transition: PlaybackTransition) -> Phase? {
        switch (phase, transition) {
        case (_, .load): .loading
        case (_, .stop): .idle
        case (.idle, .fail): nil
        case (_, .fail): .error
        case (.loading, .loaded): .ready
        case (.ready, .play), (.paused, .play): .playing
        case (.seeking, .play): .seeking(resume: .playing)
        case (.playing, .pause), (.ready, .pause): .paused
        case (.seeking(let resume), .pause): .seeking(resume: resume == .playing ? .paused : resume)
        case (.ready, .seek(let paused)), (.seeking(resume: .ready), .seek(let paused)):
            .seeking(resume: paused ? .ready : .playing)
        case (.playing, .seek(let paused)), (.paused, .seek(let paused)), (.ended, .seek(let paused)), (.seeking, .seek(let paused)):
            .seeking(resume: paused ? .paused : .playing)
        case (.seeking(.ready), .seekCompleted): .ready
        case (.seeking(.playing), .seekCompleted): .playing
        case (.seeking(.paused), .seekCompleted): .paused
        case (.playing, .reachEnd): .ended
        default: nil
        }
    }

    /// Applies `transition`; returns `false` and keeps the phase if it is not allowed.
    @discardableResult
    mutating func apply(_ transition: PlaybackTransition) -> Bool {
        guard let next = next(transition) else { return false }
        phase = next
        return true
    }
}
