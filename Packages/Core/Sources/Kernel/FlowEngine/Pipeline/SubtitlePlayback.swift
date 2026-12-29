import FlowComponents
import FlowDiagnostics
import FlowMedia
import FlowModuleAPI
import Foundation
import os

/// The subtitle track of one media (docs/architecture/subtitles.md): its `SubtitleWorker` and Subtitle thread, made by
/// `MediaPipelineBuilder` for the default track and again on each `sub.track` change. Owned by `MediaPipeline` on the
/// control plane.
final class SubtitlePlayback: PipelineStage {
    /// The media's subtitle tracks in container order, `sub.track` 1 first; empty without video.
    let tracks: [Track]
    private let setup: SubtitleSetup
    private let demux: DemuxStage
    private(set) var worker: SubtitleWorker?
    /// How the playing track's decoder and renderer were chosen; `nil` while off.
    private var choice: SubtitleSetup.Choice?
    private var thread: DataThread?
    /// `sub.track` of the track playing; `nil` while off.
    private(set) var number: Int?
    private var layout: SubtitleWorker.Layout

    /// Control plane: plays `playing` if given, the default track, made with `adjustment`; `demux` routes the track
    /// playing.
    init(
        tracks: [Track],
        setup: SubtitleSetup,
        adjustment: SubtitleAdjustment,
        playing: (number: Int, made: SubtitleSetup.Made)?,
        demux: DemuxStage
    ) {
        self.tracks = tracks
        self.setup = setup
        self.demux = demux
        layout = SubtitleWorker.Layout(target: nil, adjustment: adjustment)
        worker = playing?.made.worker
        choice = playing?.made.choice
        number = playing?.number
    }

    /// IDs of the playing track's decoder and renderer (`ActiveComponents`); `nil` while off.
    var componentIDs: SubtitleSetup.ComponentIDs? { choice?.ids }

    /// Overlays for the Render thread; `nil` while no track plays.
    var overlays: OverlayQueue? { worker?.overlays }
    var threadID: UInt64? { thread?.threadID }

    func start() {
        guard let worker else { return }
        thread = DataThread(name: "Flow.Subtitle", qualityOfService: .userInitiated) { worker.run() }
        thread?.start()
    }

    /// Wakes the Subtitle thread to notice a seek.
    func wake() {
        worker?.wakeup.signal()
    }

    func requestStop() {
        wake()
    }

    nonisolated(nonsending) func join() async {
        await thread?.join()
    }

    func setTarget(_ target: OverlayTarget) {
        guard target != layout.target else { return }
        layout.target = target
        worker?.setLayout(layout)
    }

    /// `sub.delay`, `sub.scale`, `sub.pos` changed: the Subtitle thread renders again from the clock.
    func setAdjustment(_ adjustment: SubtitleAdjustment) {
        guard adjustment != layout.adjustment else { return }
        layout.adjustment = adjustment
        worker?.setLayout(layout)
    }

    /// docs/architecture/subtitles.md#track-selection: stops the track playing, then plays track `number` (`nil`: none) with a
    /// decoder and renderer from `factories`, made off the main actor; the Demux thread re-reads it from `position`.
    /// Returns the number now playing, `nil` if the track does not exist or no decoder or renderer takes it. Run in
    /// `PipelineCommandQueue`.
    /// - Parameter again: Also if `number` is playing, to choose its decoder and renderer again
    ///   (docs/architecture/modules.md#enabling-and-disabling).
    nonisolated(nonsending) func select(
        _ number: Int?,
        factories: SubtitleFactories,
        again: Bool,
        position: () -> MediaTime
    ) async -> Int? {
        guard again || number != self.number else { return self.number }
        if let old = worker {
            // First, or the Demux thread fills the old ring nobody reads and stops, starving video and audio.
            demux.requestRoute(.init(queue: nil, refresh: nil))
            old.halt()
            await thread?.join()
            // The Subtitle thread has exited, so the old decoder and renderer are released here on the control plane.
            worker = nil
            thread = nil
            choice = nil
            self.number = nil
        }
        let shared = setup.shared
        guard !shared.isStopping else { return nil }
        var made: SubtitleSetup.Made?
        if let number {
            made = await Self.make(setup, number: number, tracks: tracks, adjustment: layout.adjustment, factories: factories)
        }
        guard !shared.isStopping, let made else { return nil }
        demux.requestRoute(.init(queue: made.worker.packets, refresh: position()))
        // The adjustment may have changed while the worker was made.
        made.worker.setLayout(layout)
        worker = made.worker
        choice = made.choice
        self.number = number
        start()
        return number
    }

    /// Whether switching to the track playing would choose another decoder or renderer from `factories` now, skipping
    /// those that failed for it (docs/architecture/modules.md#enabling-and-disabling).
    func prefersOther(_ factories: SubtitleFactories) -> Bool {
        guard let number, let choice, case .subtitle(let format) = tracks[number - 1].format else { return false }
        let decoders = ComponentSelector.subtitleDecoders(factories.decoders, for: format).factories.map(\.id)
        guard choice.decoders.preferred(decoders) == choice.ids.decoder else { return true }
        let renderers = factories.renderers.filter { $0.support(for: choice.kind) }.map(\.id)
        return choice.renderers.preferred(renderers) != choice.ids.renderer
    }

    /// `SubtitleSetup.make`, `offPool`.
    private static func make(
        _ setup: SubtitleSetup,
        number: Int,
        tracks: [Track],
        adjustment: SubtitleAdjustment,
        factories: SubtitleFactories
    ) async -> SubtitleSetup.Made? {
        await offPool { setup.make(number, tracks: tracks, adjustment: adjustment, factories: factories) }
    }
}

/// `sub.delay`, `sub.scale`, and `sub.pos` (docs/architecture/subtitles.md#adjustments).
struct SubtitleAdjustment: Sendable, Equatable {
    /// Nanoseconds the subtitles show later; negative shows them earlier.
    var delay: Int64 = 0
    var style = SubtitleStyle.default
}

/// What making a `SubtitleWorker` needs besides the track and the factories: fixed for the media.
struct SubtitleSetup: Sendable {
    /// Embedded fonts.
    var attachments: [Attachment]
    var shared: PlaybackAtomics
    var clock: PlaybackClock
    var demuxWakeup: Wakeup
    var configuration: EngineConfiguration
    /// One video frame, the probe step of animated subtitles.
    var step: MediaTime
    var onEvent: @Sendable (PipelineEvent) -> Void

    struct ComponentIDs: Sendable {
        var decoder: String
        var renderer: String
    }

    /// The decoder and renderer chosen for a track, and the candidates that failed for it.
    struct Choice: Sendable {
        var ids: ComponentIDs
        /// The decoder's; picks the renderer.
        var kind: SubtitleKind
        var decoders: ComponentSelector
        var renderers: ComponentSelector
    }

    struct Made: Sendable {
        var worker: SubtitleWorker
        var choice: Choice
    }

    /// The worker for track `number` (1-based in `tracks`) with a decoder and renderer from `factories`, or `nil` if none
    /// takes it. Control plane; may block in `make`.
    func make(_ number: Int, tracks: [Track], adjustment: SubtitleAdjustment, factories: SubtitleFactories) -> Made? {
        guard tracks.indices.contains(number - 1), case .subtitle(let format) = tracks[number - 1].format else { return nil }
        let decoders = ComponentSelector.subtitleDecoders(factories.decoders, for: format)
        var decoderChoice = ComponentSelector(.subtitleDecoder)
        var rendererChoice = ComponentSelector(.subtitleRenderer)
        var made: (decoder: any SubtitleDecoder, renderer: any SubtitleRenderer)?
        // One `Logger` call for both outcomes: each call site costs several hundred bytes.
        let outcome: String
        do throws(EngineError) {
            // One selection: a decoder counts only with a renderer for its kind; otherwise the next decoder is tried.
            try decoderChoice.select(ids: decoders.factories.map(\.id), declined: decoders.declined, make: {
                let decoder = try decoders.factories[$0].make(format)
                rendererChoice = ComponentSelector(.subtitleRenderer)
                made = try (decoder, Self.makeRenderer(for: decoder, factories: factories, attachments: attachments, selector: &rendererChoice))
            })
            outcome = ": " + (decoderChoice.chosen ?? "") + ", " + (rendererChoice.chosen ?? "")
        } catch {
            outcome = " off: " + error.description
        }
        FlowLog.engine.publish(.default, "subtitle track \(number)\(outcome)")
        guard let made, let decoderID = decoderChoice.chosen, let rendererID = rendererChoice.chosen else { return nil }
        let packets = PacketQueue(
            trackIndex: tracks[number - 1].index,
            capacity: configuration.subtitlePacketCapacity,
            // The Demux thread waits on it only when full, and room in it wakes the thread.
            lowWater: 0,
            consumerWakeup: Wakeup(),
            producerWakeup: demuxWakeup
        )
        let overlays = OverlayQueue(
            capacity: configuration.overlayCapacity,
            lowWater: configuration.overlayLowWater,
            producerWakeup: packets.consumerWakeup
        )
        let onEvent = onEvent
        let worker = SubtitleWorker(
            packets: packets,
            overlays: overlays,
            decoder: made.decoder,
            renderer: made.renderer,
            shared: shared,
            clock: clock,
            step: step,
            lookahead: configuration.overlayLookahead,
            adjustment: adjustment,
            onFailure: { onEvent(.subtitleDecode(String(describing: $0))) }
        )
        let ids = ComponentIDs(decoder: decoderID, renderer: rendererID)
        return Made(worker: worker, choice: Choice(ids: ids, kind: made.decoder.kind, decoders: decoderChoice, renderers: rendererChoice))
    }

    /// The first renderer that draws `decoder`'s kind.
    private static func makeRenderer(
        for decoder: any SubtitleDecoder,
        factories: SubtitleFactories,
        attachments: [Attachment],
        selector: inout ComponentSelector
    ) throws(EngineError) -> any SubtitleRenderer {
        let kind = decoder.kind
        var usable: [any SubtitleRendererFactory] = []
        var declined: [String] = []
        for factory in factories.renderers {
            if factory.support(for: kind) { usable.append(factory) } else { declined.append("\(factory.id): does not draw \(kind)") }
        }
        var renderer: (any SubtitleRenderer)?
        try selector.select(ids: usable.map(\.id), declined: declined, make: {
            renderer = try usable[$0].make(assHeader: decoder.assHeader, attachments: attachments)
        })
        // Set by the `make` that succeeded.
        return renderer.unsafelyUnwrapped
    }
}
