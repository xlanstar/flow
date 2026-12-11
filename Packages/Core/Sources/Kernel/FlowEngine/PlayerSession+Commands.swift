import FlowController
import FlowPlayerAPI

// MARK: Commands and properties

extension PlayerSession {
    /// Handlers throw `PlayerError`, or `CancellationError` when a newer `load` or `stop` replaced the load.
    func registerCommands() {
        player.register(.load) { [weak self] request in try await Self.reporting { try await self?.load(request) } }
        player.register(.seek) { [weak self] request in try await Self.reporting { try self?.seek(request) } }
        player.register(.play) { [weak self] in try await Self.reporting { try self?.setPaused(false) } }
        player.register(.pause) { [weak self] in try await Self.reporting { try self?.setPaused(true) } }
        player.register(.stop) { [weak self] in await self?.stop() }
        player.register(.frameStep) { [weak self] request in try await Self.reporting { try self?.stepFrame(request) } }
    }

    private static func reporting(_ body: () async throws -> Void) async throws {
        do {
            try await body()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw PlayerError(error)
        }
    }

    /// `play` and `pause`: without media they would only store an intent, which reads as success.
    private func setPaused(_ paused: Bool) throws {
        guard player.value(of: .playbackPath) != nil else { throw PlayerError(.notLoaded) }
        try player.set(.playbackPaused, to: paused)
    }

    func unregisterCommands() {
        player.unregister(.load)
        player.unregister(.seek)
        player.unregister(.play)
        player.unregister(.pause)
        player.unregister(.stop)
        player.unregister(.frameStep)
    }

    func observeProperties() {
        observers += [
            player.observe(.playbackPaused) { [weak self] paused in
                if paused { self?.pause() } else { self?.play() }
            },
            player.observe(.playbackRate) { [weak self] _ in self?.applyRate() },
            player.observe(.videoSync) { [weak self] _ in self?.applyPacing() },
            player.observe(.audioVolume) { [weak self] _ in self?.applyAudioGain() },
            player.observe(.audioMute) { [weak self] _ in self?.applyAudioGain() },
            player.observe(.audioNormalize) { [weak self] _ in self?.applyAudioGain() },
            player.observe(.audioPassthrough) { [weak self] _ in self?.applyAudioPassthrough() },
            player.observe(.subTrack) { [weak self] number in self?.switchSubtitle(to: number) },
            player.observe(.subDelay) { [weak self] _ in self?.applySubtitleAdjustment() },
            player.observe(.subScale) { [weak self] _ in self?.applySubtitleAdjustment() },
            player.observe(.subPos) { [weak self] _ in self?.applySubtitleAdjustment() },
            player.observe(.videoRotate) { [weak self] _ in
                self?.publishDisplaySize()
                self?.recompileDisplay()
            },
            player.observe(.renderScale) { [weak self] _ in self?.recompileDisplay() },
            player.observe(.renderScaleLight) { [weak self] _ in self?.recompileDisplay() },
            player.observe(.renderToneMap) { [weak self] _ in self?.recompileDisplay() },
            player.observe(.renderDither) { [weak self] _ in self?.recompileDisplay() },
            player.observe(.renderFrameNodes) { [weak self] _ in self?.frameNodesChanged() },
            player.observe(.renderNodeTypes) { [weak self] _ in self?.frameNodesChanged() },
            player.observe(.renderDisplayNodes) { [weak self] _ in self?.displayNodeEntriesChanged() },
        ] + [PropertyKey<Int>.videoBrightness, .videoContrast, .videoSaturation, .videoGamma].map { key in
            player.observe(key) { [weak self] _ in self?.recompileDisplay() }
        }
    }

    func applyRate() {
        let rate = player.value(of: .playbackRate)
        pipeline?.setRate(rate)
        applyPacing()
        applyAudioPassthrough()
    }

    /// The display paces the video by `playback.rate` and `video.sync`.
    func applyPacing() {
        binding?.setPacing(PacingOptions(player))
    }

    /// Passthrough needs rate 1: the output cannot time-stretch the bursts (docs/architecture/audio.md#passthrough).
    var allowsAudioPassthrough: Bool {
        player.value(of: .audioPassthrough) && player.value(of: .playbackRate) == 1
    }

    /// `audio.passthrough` or `playback.rate` changed whether audio may pass through: the audio track follows in the
    /// pipeline's commands, decoding again from the position if its output changes.
    private func applyAudioPassthrough() {
        let allowed = allowsAudioPassthrough
        guard let pipeline, pipeline.audioPassthrough != allowed, let ticket = loads.loadedTicket else { return }
        pipeline.audioPassthrough = allowed
        handle(.audioPassthrough, from: ticket)
    }

    func applyAudioGain() {
        pipeline?.setVolume(player.value(of: .audioVolume), muted: player.value(of: .audioMute))
        pipeline?.setNormalizing(player.value(of: .audioNormalize))
    }
}
