import FlowModuleAPI
import Synchronization

/// What a packet-consuming thread does (Video decode, Audio decode, Subtitle), run by `PacketConsumerLoop`. Called only on
/// that thread while it runs.
protocol PacketStage: AnyObject {
    /// A new seek generation: flush and drop what belongs to older ones. `first` on the first sync of a loop that starts
    /// without a generation.
    func reset(to seek: SeekEpoch, first: Bool)
    /// Whether to take a packet now. Wait conditions call it too, so it may only make idempotent updates (`Refill`).
    func admitsPackets() -> Bool
    func decode(_ packet: Packet) throws
    /// The generation's end of stream: drain the decoder.
    func drain(_ generation: Generation) throws
    /// After `drain`, also after it threw.
    func didDrain(_ generation: Generation)
    /// Work besides packets (an end mark to write, overlays to render), when no packet is taken. Returns whether to look
    /// again before waiting.
    func work() -> Bool
    /// Whether `work()` has something to do now; part of the wait condition.
    var hasWork: Bool { get }
    /// `decode` or `drain` threw: `true` if the stage handles it (a decoder reset), else it fails.
    func recover(from error: any Error) -> Bool
    /// The stage failed: log, and settle what it owes the generation (e.g. its end).
    func didFail(_ error: any Error)
}

/// The loop of a packet-consuming thread (docs/architecture/engine.md#batched-wakeups): halt and stop, waiting on the packet
/// ring's consumer wakeup, generation sync, dropping stale packets, and reporting a failure once. After a failure,
/// packets the stage admits are taken and dropped, so a stalled ring cannot stop the Demux thread.
// @unchecked: `generation`, `started`, and `failed` belong to the consumer thread while it runs; the control plane sets
// `failed` only after `halt()` + join.
final class PacketConsumerLoop<Stage: PacketStage>: @unchecked Sendable {
    let packets: PacketQueue
    private let shared: PlaybackAtomics
    private let halted = Atomic<Bool>(false)
    private let onFailure: @Sendable (any Error) -> Void
    /// The generation the stage was last reset to.
    private(set) var generation: Generation
    private var started: Bool
    /// The stage cannot go on until the control plane replaces its decoder.
    var failed = false

    /// - Parameter resetsFirst: Reset the stage when it first runs, even in the current generation.
    init(packets: PacketQueue, shared: PlaybackAtomics, resetsFirst: Bool, onFailure: @escaping @Sendable (any Error) -> Void) {
        self.packets = packets
        self.shared = shared
        self.onFailure = onFailure
        generation = shared.currentGeneration
        started = !resetsFirst
    }

    var wakeup: Wakeup { packets.consumerWakeup }

    /// Control plane. Makes `run` return; `resume()` before running again.
    func halt() {
        halted.store(true, ordering: .releasing)
        wakeup.signal()
    }

    /// Control plane, after `halt()` + join.
    func resume() {
        halted.store(false, ordering: .releasing)
    }

    private var shouldExit: Bool {
        shared.isStopping || halted.load(ordering: .acquiring)
    }

    func run(_ stage: Stage) {
        while !shouldExit {
            step(stage)
        }
    }

    /// One turn of `run`: syncs the generation, then decodes or drains one entry, does other work, or waits.
    func step(_ stage: Stage) {
        sync(stage)
        guard stage.admitsPackets(), let entry = packets.pop() else {
            dropStale()
            if !stage.work() { wait(for: stage) }
            return
        }
        switch entry {
        case .packet(let packet):
            guard isCurrent(Generation(packet.generation), stage), !failed else { return }
            do {
                try stage.decode(packet)
            } catch {
                handle(error, stage)
            }
        case .end(let end):
            guard isCurrent(end, stage), !failed else { return }
            do {
                try stage.drain(end)
            } catch {
                handle(error, stage)
            }
            stage.didDrain(end)
        }
    }

    /// Woken by a push into the empty ring, a consumer downstream making room, a seek, or the control plane.
    private func wait(for stage: Stage) {
        wakeup.wait { [self] in
            shouldExit || shared.currentGeneration != generation || stage.hasWork
                || (stage.admitsPackets() && !packets.ring.isEmpty)
        }
    }

    /// Also runs first in `run`, so a generation that changed while halted is handled too.
    private func sync(_ stage: Stage) {
        let seek = shared.seek
        guard seek.generation != generation || !started else { return }
        generation = seek.generation
        let first = !started
        started = true
        stage.reset(to: seek, first: first)
    }

    /// Drops the leading packets of older generations, also while the stage takes none: paused audio decodes nothing, and
    /// a full ring of them would keep the Demux thread from reading the seek's packets for the other tracks.
    private func dropStale() {
        while let entry = packets.ring.peek(), entry.generation.isOlder(than: generation) {
            _ = packets.pop()
        }
    }

    /// Whether an item of `itemGeneration` belongs to the current generation, syncing first if it is newer.
    private func isCurrent(_ itemGeneration: Generation, _ stage: Stage) -> Bool {
        if itemGeneration != generation { sync(stage) }
        return itemGeneration == generation
    }

    private func handle(_ error: any Error, _ stage: Stage) {
        guard !stage.recover(from: error) else { return }
        failed = true
        stage.didFail(error)
        onFailure(error)
    }
}
