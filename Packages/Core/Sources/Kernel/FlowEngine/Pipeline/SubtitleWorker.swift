import FlowDiagnostics
import FlowMedia
import FlowModuleAPI
import os
import Synchronization

/// Subtitle thread (docs/architecture/subtitles.md#subtitle-thread): decodes the subtitle track's packets as they arrive
/// and renders overlays ahead of the clock into the `OverlayQueue`.
///
/// Probes the renderer at event boundaries and, while an event shows, at every video frame step (animations); writes an
/// entry only when the overlay changed. Rendering stops `lookahead` past the clock, or when the queue is full, and resumes
/// when the Render thread passes `refillAt` or takes the queue down to its low water. A decoder error stops decoding;
/// the control plane then turns the track off.
///
/// Spans, probes, and renders are in subtitle time, the media time minus `sub.delay`; overlay entries and `refillAt` are
/// in media time, so the Render thread does not know the delay (docs/architecture/subtitles.md#adjustments).
// @unchecked: `decoder`, `renderer`, and the private state belong to the Subtitle thread while it runs; the control
// plane reads them only after `halt()` + join.
final class SubtitleWorker: PacketStage, @unchecked Sendable {
    /// When a subtitle event shows, in subtitle nanoseconds; `end` is `.max` until a later event starts.
    private struct Span {
        var start: Int64
        var end: Int64
    }

    /// Where and how overlays are drawn; any change renders again from the clock.
    struct Layout: Equatable {
        /// `nil` until the display has a plan: subtitles decode but do not render.
        var target: OverlayTarget?
        var adjustment: SubtitleAdjustment
    }

    /// Spans ended this long before the clock are kept, so that a `sub.delay` change by up to this much shows them again.
    static let retention: Int64 = 10_000_000_000

    let overlays: OverlayQueue
    let decoder: any SubtitleDecoder
    let renderer: any SubtitleRenderer
    private let shared: PlaybackAtomics
    private let clock: PlaybackClock
    /// Control plane to Subtitle thread; only the latest counts.
    private let layouts = LatestMailbox<Layout>()
    private let loop: PacketConsumerLoop<SubtitleWorker>
    /// Probe interval while an event shows: one video frame.
    private let step: Int64
    private let lookahead: Int64

    private var layout: Layout
    private var spans: [Span] = []
    private var serial: UInt32 = 0
    /// Next probe time, in subtitle time; `nil` until an event lies ahead of the last probe.
    private var next: Int64?
    /// Last probe time of the serial; `nil` until its first entry is written.
    private var probed: Int64?
    private var last: OverlayFrame?
    /// Earliest event start decoded since the last render.
    private var earliest: Int64?
    /// A seek whose clock starts at its first frame, not at the target; rendering waits until that frame is known.
    private var awaitingStart: Generation?
    /// The decoder's events of one packet; reused.
    private var decoded: [SubtitleEvent] = []

    init(
        packets: PacketQueue,
        overlays: OverlayQueue,
        decoder: any SubtitleDecoder,
        renderer: any SubtitleRenderer,
        shared: PlaybackAtomics,
        clock: PlaybackClock,
        step: MediaTime,
        lookahead: Double,
        adjustment: SubtitleAdjustment,
        onFailure: @escaping @Sendable (any Error) -> Void
    ) {
        loop = PacketConsumerLoop(packets: packets, shared: shared, resetsFirst: true, onFailure: onFailure)
        self.overlays = overlays
        self.decoder = decoder
        self.renderer = renderer
        self.shared = shared
        self.clock = clock
        self.step = max(step.nanoseconds, 1_000_000)
        self.lookahead = Int64(lookahead * 1e9)
        layout = Layout(target: nil, adjustment: adjustment)
        spans.reserveCapacity(64)
        decoded.reserveCapacity(8)
    }

    var packets: PacketQueue { loop.packets }
    var wakeup: Wakeup { loop.wakeup }

    /// Control plane. Where and how overlays are drawn from now on.
    func setLayout(_ layout: Layout) {
        layouts.post(layout)
        wakeup.signal()
    }

    /// Control plane. Makes `run` return before the worker is released.
    func halt() {
        loop.halt()
    }

    func run() {
        loop.run(self)
    }

    // MARK: PacketStage

    /// A seek: drop everything and render again from where its clock starts; the first sync (thread start, maybe
    /// mid-playback) starts at the clock.
    func reset(to seek: SeekEpoch, first: Bool) {
        decoder.flush()
        renderer.flush()
        spans.removeAll(keepingCapacity: true)
        earliest = nil
        if first || seek.landing.clockStartsAtTarget {
            awaitingStart = nil
            beginSerial(at: (first ? max(seek.target, now) : seek.target) &- delay)
        } else {
            // A keyframe or frame step lands on a frame before or after the target; the overlay must match that frame.
            awaitingStart = seek.generation
            beginSerial(at: nil)
            // The Render thread wakes this thread every vsync until then, including the one that chooses the frame.
            overlays.refillAt.store(.min, ordering: .relaxed)
        }
    }

    /// Packets are decoded as soon as they arrive.
    func admitsPackets() -> Bool { true }

    func decode(_ packet: Packet) throws {
        decoded.removeAll(keepingCapacity: true)
        try decoder.decode(packet, into: &decoded)
        for event in decoded {
            let start = add(event)
            earliest = min(earliest ?? start, start)
        }
    }

    func drain(_ generation: Generation) throws {}

    func didDrain(_ generation: Generation) {}

    /// With the packets decoded: follows a new layout and renders ahead.
    func work() -> Bool {
        placeDecoded()
        syncLayout()
        resolveStart()
        renderAhead()
        return false
    }

    var hasWork: Bool {
        layouts.hasValue || awaitingStart.map { start(of: $0) != nil } == true || hasRenderWork(now: now)
    }

    func recover(from error: any Error) -> Bool { false }

    // Cold: keeps the error path out of the per-packet loop.
    /// Decoding stops; the control plane turns the track off.
    @inline(never)
    func didFail(_ error: any Error) {
        FlowLog.engine.failure(.error, "subtitle decode failed", error)
        overlays.refillAt.store(.max, ordering: .relaxed)
    }

    // MARK: Thread

    private var now: Int64 { clock.now().nanoseconds }
    /// `sub.delay` in nanoseconds: subtitle time plus it is media time.
    private var delay: Int64 { layout.adjustment.delay }

    private func hasRenderWork(now: Int64) -> Bool {
        guard layout.target != nil, !loop.failed, let next, !overlays.isFull else { return false }
        return probed == nil || next &+ delay <= now &+ lookahead
    }

    private func syncLayout() {
        guard let latest = layouts.take(), latest != layout else { return }
        layout = latest
        beginSerial(at: awaitingStart == nil ? now &- delay : nil)
    }

    /// Where the clock of `generation` starts, once known. The Render thread may choose the first frame before its writer
    /// publishes it, and wakes this thread right after.
    private func start(of generation: Generation) -> Int64? {
        shared.startTime(of: generation) ?? shared.shownFrame.pts(in: generation)
    }

    /// Renders from the awaited start once it is known.
    private func resolveStart() {
        guard let generation = awaitingStart, let start = start(of: generation) else { return }
        awaitingStart = nil
        overlays.refillAt.store(.max, ordering: .relaxed)
        beginSerial(at: start &- delay)
    }

    /// Replaces what is queued: entries from here on carry a new serial, starting at subtitle time `time`, no later than
    /// the clock or where a seek's clock is about to hold; `nil` renders nothing until a start is set.
    private func beginSerial(at time: Int64?) {
        serial &+= 1
        overlays.serial.store(serial, ordering: .releasing)
        next = time
        probed = nil
        last = nil
    }

    // MARK: Decode

    /// After a batch of packets: an event starting before what is already rendered renders again from the clock.
    private func placeDecoded() {
        guard let earliest else { return }
        self.earliest = nil
        let current = now &- delay
        spans.removeAll { $0.end <= current &- Self.retention }
        if let probed, earliest <= probed {
            // Already rendered past its start: render again from the clock.
            beginSerial(at: current)
        } else if let probed {
            next = nextProbe(after: probed)
        }
    }

    /// Hands `event` to the renderer and records its span; returns its start.
    private func add(_ event: SubtitleEvent) -> Int64 {
        renderer.add(event)
        let start = event.pts.nanoseconds
        let end = event.duration.map { start &+ $0.nanoseconds } ?? .max
        // Events without a duration last until the next one.
        for index in spans.indices where spans[index].end == .max && spans[index].start < start {
            spans[index].end = start
        }
        spans.append(Span(start: start, end: end))
        return start
    }

    // MARK: Render

    private func renderAhead() {
        guard let target = layout.target, !loop.failed, awaitingStart == nil else { return }
        let style = layout.adjustment.style
        let current = now &- delay
        var due = false
        while let time = next {
            if probed != nil, time > current &+ lookahead {
                overlays.refillAt.store(time &+ delay &- lookahead / 2, ordering: .relaxed)
                break
            }
            guard !overlays.isFull else {
                // Taking entries down to the low water wakes this thread; a passed `refillAt` would on every vsync.
                overlays.refillAt.store(.max, ordering: .relaxed)
                break
            }
            let frame = renderer.render(at: MediaTime(nanoseconds: time), target: target, style: style)
            let changed = if let frame { !frame.isSame(as: last) } else { last != nil }
            if probed == nil || changed {
                overlays.push(OverlayEntry(start: time &+ delay, frame: frame, serial: serial))
                last = frame
                // A serial's first entry shows at once, also when the clock has yet to move to a frame step's frame.
                if probed == nil || time <= current { due = true }
            }
            probed = time
            next = nextProbe(after: time)
        }
        if next == nil { overlays.refillAt.store(.max, ordering: .relaxed) }
        // Without this, ended spans would pile up until the next packet.
        spans.removeAll { $0.end <= current &- Self.retention }
        // A paused Render thread draws nothing until woken.
        if due { overlays.wakeConsumer() }
    }

    /// The next event boundary after `time`, or one frame later while an event shows; `nil` if no event lies ahead.
    private func nextProbe(after time: Int64) -> Int64? {
        var result = Int64.max
        var showing = false
        for span in spans {
            if span.start > time {
                result = min(result, span.start)
            } else if span.end > time {
                showing = true
                result = min(result, span.end)
            }
        }
        if showing { result = min(result, time &+ step) }
        return result == .max ? nil : result
    }
}
