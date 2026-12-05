import FlowDiagnostics
import FlowMedia
import FlowModuleAPI
import os

/// Demux thread: reads packets from a `PacketSource` and has a `PacketRouter` route them, until every enabled track has
/// `readahead` queued; then sleeps until a decode thread takes its ring down to the low water, so it reads in bursts. A
/// full ring wakes it as soon as it has room (`WakingRing`).
/// A demuxer error is fatal: reported once, then the thread exits. `requestStop()` cancels the source, so a read stalled
/// on I/O does not hold up the stop.
// @unchecked: `router` and the private state are touched only by the Demux thread after `start`; the control plane
// talks to it through `seeks`, `routes`, atomics, and `PacketSource.cancel()`.
@_spi(Benchmark) public final class DemuxWorker: @unchecked Sendable {
    struct DemuxSeek {
        var target: MediaTime
        var mode: SeekMode
        var generation: Generation
    }

    /// Subtitle slot `slot`'s ring from now on (`nil`: none); re-reads from `refresh` to fill it.
    struct SubtitleRoute {
        var slot = 0
        var queue: PacketQueue?
        var refresh: MediaTime?
    }

    let wakeup: Wakeup
    private let source: PacketSource
    private let router: PacketRouter
    private let shared: PlaybackAtomics
    private let readahead: Int
    /// Only the latest seek and route of each slot matter: each replaces what an earlier one would have done.
    private let seeks = LatestMailbox<DemuxSeek>()
    private let routes: [LatestMailbox<SubtitleRoute>]
    private let onError: @Sendable (any Error) -> Void
    private var failed = false

    /// - Parameter subtitles: The subtitle slots' rings.
    init(
        source: PacketSource,
        wakeup: Wakeup,
        shared: PlaybackAtomics,
        queues: [PacketQueue],
        subtitles: [PacketQueue?],
        readahead: Int,
        onError: @escaping @Sendable (any Error) -> Void
    ) {
        self.source = source
        self.wakeup = wakeup
        self.shared = shared
        router = PacketRouter(queues: queues, subtitles: subtitles)
        routes = subtitles.map { _ in LatestMailbox() }
        self.readahead = readahead
        self.onError = onError
    }

    /// For Benchmarks: reads `source` into `queues` without subtitle slots; reports nothing.
    public convenience init(source: PacketSource, shared: PlaybackAtomics, queues: [PacketQueue], readahead: Int) {
        self.init(source: source, wakeup: Wakeup(), shared: shared, queues: queues, subtitles: [], readahead: readahead, onError: { _ in })
    }

    /// Control plane. Store the new generation in `shared` before calling.
    func requestSeek(_ command: DemuxSeek) {
        seeks.post(command)
        wakeup.signal()
    }

    /// Control plane. Routes a subtitle slot to `route.queue`, enabling its track and disabling the previous one.
    func requestRoute(_ route: SubtitleRoute) {
        routes[route.slot].post(route)
        wakeup.signal()
    }

    /// Control plane, after `shared.stopping` is set: cancels the source and wakes the thread to exit.
    func requestStop() {
        source.cancel()
        wakeup.signal()
    }

    func run() {
        while !shared.isStopping, !failed {
            step()
        }
    }

    /// One turn of `run`: applies a route or a seek, pushes end markers, waits, or reads and routes one packet.
    public func step() {
        for slot in routes.indices {
            if let route = routes[slot].take() {
                apply(route)
                return
            }
        }
        if let command = seeks.take() {
            apply(command)
            return
        }
        if router.atEnd {
            // Sleeps until a seek, stop, or room for an outstanding end marker (PERF-04).
            router.pushEnds()
            waitForWork()
            return
        }
        if router.isSaturated(readahead: readahead) {
            waitForWork()
            return
        }
        if router.hasPending {
            if !router.pushPending() { waitForWork() }
            return
        }
        readNext()
    }

    private func readNext() {
        FlowSignpost.begin(FlowSignpost.demux)
        let packet: Packet?
        do {
            packet = try source.read()
        } catch {
            FlowSignpost.end(FlowSignpost.demux)
            fail(error, "readPacket")
            return
        }
        FlowSignpost.end(FlowSignpost.demux)
        if let packet {
            router.route(packet)
        } else {
            router.finishStream()
        }
    }

    /// Unseekable (a live stream): the new generation goes on from the packets read next, from each track's next keyframe.
    private func apply(_ command: DemuxSeek) {
        guard source.isSeekable else { return router.begin(command.generation, fromKeyframes: true) }
        router.begin(command.generation)
        do {
            try source.seek(to: command.target, mode: command.mode)
        } catch {
            fail(error, "seek")
        }
    }

    /// Enables the new subtitle track and, unless a seek is about to reposition anyway or the source cannot, re-reads from
    /// the keyframe before the router's `rereadTarget`; unseekable, the track starts with the packets read next.
    private func apply(_ route: SubtitleRoute) {
        router.setSubtitle(route.queue, slot: route.slot)
        source.setEnabledTracks(router.enabledTracks)
        guard route.queue != nil, let refresh = route.refresh, !seeks.hasValue, source.isSeekable else { return }
        do {
            try source.seek(to: router.rereadTarget(from: refresh), mode: .keyframe)
        } catch {
            fail(error, "seek")
            return
        }
        router.beginReread()
    }

    /// Not an end of stream: the control plane fails the playback, so queued packets need not play out. Once stopping,
    /// the error is the cancelled source's and goes unreported.
    private func fail(_ error: any Error, _ call: String) {
        failed = true
        router.dropPending()
        guard !shared.isStopping else { return }
        FlowLog.demux.failure(.error, "\(call) failed", error)
        onError(error)
    }

    private func waitForWork() {
        wakeup.wait { [self] in
            if shared.isStopping || seeks.hasValue || routes.contains(where: \.hasValue) { return true }
            if router.atEnd { return router.canPushEnds }
            return !router.isSaturated(readahead: readahead)
        }
    }
}
