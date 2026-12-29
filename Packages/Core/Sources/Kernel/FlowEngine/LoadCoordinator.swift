/// Serializes `load` and `stop` (docs/architecture/engine.md#state-machine-and-seeking): a load goes from `opening` through `building`
/// and `binding` to `loaded`, and a newer load or a stop supersedes it in any phase, cancelling the media it opens.
/// Routes each pipeline's data-plane events by the load that built it, and lets loads wait for an attach in progress.
@MainActor
final class LoadCoordinator {
    /// One `load` call.
    struct Ticket: Equatable, Sendable {
        fileprivate let serial: Int
        /// Cancels the media source and demuxer the load opens, if superseded while `opening` or `building`.
        let cancellation: MediaCancellation

        static func == (lhs: Ticket, rhs: Ticket) -> Bool { lhs.serial == rhs.serial }
    }

    enum Phase {
        /// Nothing loaded or loading.
        case idle
        /// Waits for an attach, then opens the media if `replacing` is loaded, which plays on until the load unloads it.
        case opening(Ticket, replacing: Ticket?)
        /// `MediaPipelineBuilder.build` runs; events of its pipeline wait for `loaded`.
        case building(Ticket)
        /// Built, with its threads running, while the display binds; events still wait.
        case binding(Ticket, MediaPipeline)
        /// The session holds the pipeline.
        case loaded(Ticket)
    }

    private(set) var phase = Phase.idle
    private var serial = 0
    /// Events reported while `building` or `binding`.
    private var pending: [PipelineEvent] = []
    private var attachesInProgress = 0
    private var attachWaiters: [CheckedContinuation<Void, Never>] = []

    // MARK: Phases

    /// A `load` starts in `opening`, superseding the load in progress.
    func begin() -> Ticket {
        serial += 1
        let ticket = Ticket(serial: serial, cancellation: MediaCancellation())
        let loaded = loadedTicket
        supersede()
        phase = .opening(ticket, replacing: loaded)
        return ticket
    }

    /// `stop`: supersedes the load in progress and the media loaded.
    func cancel() {
        supersede()
        phase = .idle
    }

    /// The load is the latest and was not stopped.
    func isCurrent(_ ticket: Ticket) -> Bool {
        switch phase {
        case .idle: false
        case .opening(let current, _), .building(let current), .binding(let current, _), .loaded(let current): current == ticket
        }
    }

    // Each phase change is for the current load only: the caller checks `isCurrent` first.

    /// From `opening`, with the media it replaces unloaded.
    func build(_ ticket: Ticket) {
        guard case .opening(ticket, nil) = phase else {
            assertionFailure("Not opening, or the media is still loaded")
            return
        }
        phase = .building(ticket)
    }

    /// From `building`: `pipeline` binds the display.
    func bind(_ ticket: Ticket, _ pipeline: MediaPipeline) {
        guard case .building(ticket) = phase else {
            assertionFailure("Not building")
            return
        }
        // The pipeline cancels its media from now on (`requestStop`).
        ticket.cancellation.disarm()
        phase = .binding(ticket, pipeline)
    }

    /// From `building` or `binding`: the session holds the pipeline. Returns the events held for it.
    func finish(_ ticket: Ticket) -> [PipelineEvent] {
        switch phase {
        case .building(ticket), .binding(ticket, _): phase = .loaded(ticket)
        default: assertionFailure("Not building or binding")
        }
        ticket.cancellation.disarm()
        defer { pending = [] }
        return pending
    }

    /// The build or display binding failed.
    func fail(_ ticket: Ticket) {
        guard isCurrent(ticket) else { return }
        pending = []
        phase = .idle
    }

    /// The session unloaded or detached the media loaded; its events are dropped from now on.
    func unloaded() {
        switch phase {
        case .loaded: phase = .idle
        case .opening(let ticket, _): phase = .opening(ticket, replacing: nil)
        default: break
        }
    }

    // MARK: Events

    /// Whether an event from the pipeline `ticket` built goes to the media loaded now. Holds it while that pipeline is
    /// built or binds the display, for `finish`; drops it once the pipeline is superseded or unloaded.
    func admit(_ event: PipelineEvent, from ticket: Ticket) -> Bool {
        switch phase {
        case .building(ticket), .binding(ticket, _):
            pending.append(event)
            return false
        default:
            return loadedTicket == ticket
        }
    }

    /// The media loaded is from `ticket`'s load.
    func isLoaded(_ ticket: Ticket) -> Bool {
        loadedTicket == ticket
    }

    /// The load whose media is loaded.
    var loadedTicket: Ticket? {
        switch phase {
        case .loaded(let ticket), .opening(_, replacing: let ticket?): ticket
        default: nil
        }
    }

    /// Media still opening or building is cancelled, so a stalled read returns; a pipeline still binding the display is
    /// stopped now. Their `load` shuts down what it made.
    private func supersede() {
        switch phase {
        case .opening(let ticket, _), .building(let ticket): ticket.cancellation.cancel()
        case .binding(_, let pipeline): pipeline.requestStop()
        case .idle, .loaded: break
        }
        pending = []
    }

    // MARK: Attach

    /// Counted before `attach` suspends, so a load issued right after it starts finds it.
    func attachBegan() {
        attachesInProgress += 1
    }

    func attachEnded() {
        attachesInProgress -= 1
        guard attachesInProgress == 0 else { return }
        let waiters = attachWaiters
        attachWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// Returns once no attach is in progress; at once if none is, without suspending (PERF-02).
    func waitForAttach() async {
        guard attachesInProgress > 0 else { return }
        await withCheckedContinuation { attachWaiters.append($0) }
    }
}
