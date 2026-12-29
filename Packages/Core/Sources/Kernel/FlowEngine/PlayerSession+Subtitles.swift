import FlowController
import FlowModuleAPI
import FlowPlayerAPI

extension PlayerSession {
    /// `sub.track` changed: switches the subtitle track (docs/architecture/subtitles.md#track-selection), then publishes the track
    /// actually playing, `playback.tracks`, and `trackSwitched`.
    func switchSubtitle(to number: Int?) {
        // Compared in the queue: a switch queued or running may change the track playing before this runs.
        guard let pipeline else { return }
        pipeline.commands.enqueueSubtitleSwitch { [weak self] isCurrent in
            guard let self, pipeline === self.pipeline, number != pipeline.subtitles.number else { return }
            binding?.setOverlays(nil)
            // The factories registered now: modules may have been disabled since the load.
            let playing = await pipeline.selectSubtitle(number, factories: SubtitleFactories(store, display: display.runtime))
            guard pipeline === self.pipeline else { return }
            binding?.setOverlays(pipeline.subtitles.overlays)
            // A later change already holds the property and switches next.
            guard isCurrent() else { return }
            publishSubtitleSwitch(pipeline, playing: playing)
        }
    }

    /// docs/architecture/modules.md#enabling-and-disabling: plays the subtitle track again if a switch to it would choose
    /// another decoder or renderer now; turns subtitles off if none takes it. Run in `PipelineCommandQueue`.
    func reselectSubtitles(_ pipeline: MediaPipeline) async {
        let factories = SubtitleFactories(store, display: display.runtime)
        guard pipeline.subtitles.prefersOther(factories) else { return }
        let number = pipeline.subtitles.number
        binding?.setOverlays(nil)
        let playing = await pipeline.selectSubtitle(number, factories: factories, again: true)
        guard pipeline === self.pipeline else { return }
        binding?.setOverlays(pipeline.subtitles.overlays)
        // Unless a later switch already holds the property and switches next.
        if playing != number, player.value(of: .subTrack) == number { publishSubtitleSwitch(pipeline, playing: playing) }
    }

    /// The track actually playing, after a switch.
    private func publishSubtitleSwitch(_ pipeline: MediaPipeline, playing: Int?) {
        player.publish(.subTrack, playing)
        player.publish(.playbackTracks, pipeline.trackList)
        player.emit(.trackSwitched)
    }

    /// `sub.delay`, `sub.scale`, `sub.pos`.
    var subtitleAdjustment: SubtitleAdjustment {
        SubtitleAdjustment(
            delay: Int64((player.value(of: .subDelay) * 1e9).rounded()),
            style: SubtitleStyle(scale: player.value(of: .subScale), position: player.value(of: .subPos))
        )
    }

    /// docs/architecture/subtitles.md#adjustments: the Subtitle thread renders again from the clock.
    func applySubtitleAdjustment() {
        pipeline?.subtitles.setAdjustment(subtitleAdjustment)
    }
}
