import FlowComponents
import FlowDiagnostics
import os

/// What a data-plane event does to the loaded pipeline (docs/architecture/engine.md#decoding): a demuxer error fails the
/// playback (docs/architecture/engine.md#state-machine-and-seeking); a decoder error switches to the next decoder and a reset keeps
/// it; an audio output format change renews the audio decoder's output (docs/architecture/audio.md#audio-graph), and with a
/// passthrough change may replace the output (docs/architecture/audio.md#passthrough); a Frame Graph built again (a
/// bypass) has frames to start over, unless a seek since starts on it, or takes another decoder for its first segment.
/// Each but the demuxer error then decodes again from the position. Also replaces decoders and the audio output when
/// the registered components change (`reselect`).
/// Run in the pipeline's `PipelineCommandQueue`.
@MainActor
final class PipelineEventPolicy {
    /// Decodes `pipeline` again from the position in a new generation; not a seek.
    var restartDecoding: @MainActor (MediaPipeline) -> Void = { _ in }
    /// Has the display compile for `pipeline`'s video output (`DisplayBinding.setSource`).
    var setSource: @MainActor (MediaPipeline) -> Void = { _ in }
    /// Turns `sub.track` off.
    var turnSubtitlesOff: @MainActor () -> Void = {}
    private let store: ComponentStore
    /// Generation that decoding restarted in after the last video decoder reset; a reset in it before any frame is a
    /// failure.
    private var resetGeneration: Generation?

    init(store: ComponentStore) {
        self.store = store
    }

    /// The media was unloaded.
    func reset() {
        resetGeneration = nil
    }

    /// - Throws: What fails the playback.
    func apply(_ event: PipelineEvent, to pipeline: MediaPipeline) async throws {
        var keepsVideoDecoder = false
        switch event {
        case .demux(let message, let failureReason):
            FlowLog.engine.publish(.error, "demux error: \(message)")
            throw EngineError.demuxFailed(message, failureReason: failureReason)
        case .videoDecode(let message):
            FlowLog.engine.publish(.error, "video decode error: \(message); trying next decoder")
            guard try await replaceVideoDecoder(pipeline, reason: message) else { return }
        case .videoReset(let generation):
            // A seek since then already decodes again from a keyframe.
            guard generation == pipeline.generation else { return }
            if generation == resetGeneration, !pipeline.progress().videoQueued {
                FlowLog.engine.publish(.error, "video decoder reset again before a frame; trying next decoder")
                guard try await replaceVideoDecoder(pipeline, reason: "reset again before a frame") else { return }
            } else {
                FlowLog.engine.publish(.default, "video decoder reset; decoding again from the previous keyframe")
                keepsVideoDecoder = true
            }
        case .audioDecode(let message):
            FlowLog.engine.publish(.error, "audio decode error: \(message); trying next decoder")
            let factories = store.audioDecoderFactories
            let outputs = store.audioOutputFactories
            guard let audio = pipeline.audio,
                  try await renewAudio(pipeline, { try await audio.replaceDecoder(factories, outputs: outputs, reason: message) }) else { return }
        case .audioOutputFormat, .audioPassthrough:
            let factories = store.audioDecoderFactories
            let outputs = store.audioOutputFactories
            let allowed = pipeline.audioPassthrough
            let formatChanged = if case .audioOutputFormat = event { true } else { false }
            guard let audio = pipeline.audio, try await renewAudio(pipeline, {
                try await audio.renewOutput(passthrough: allowed, formatChanged: formatChanged, outputs: outputs, factories: factories)
            }) else { return }
        case .subtitleDecode(let message):
            FlowLog.engine.publish(.error, "subtitle decode error: \(message); subtitles off")
            turnSubtitlesOff()
            return
        case .frameGraphRebuilt(let rebuild):
            defer { rebuild.applied() }
            guard rebuild.needsDecoder else {
                frameGraphRebuilt(pipeline, rebuild)
                return
            }
            FlowLog.engine.publish(.default, "frame graph rebuilt (\(rebuild.reason)); its first segment takes another decoder")
            guard let video = pipeline.video, try await video.replaceDecoder(for: rebuild.stage, factories: store.videoDecoderFactories) else {
                return
            }
        }
        // With the new decoder or the kept one (flushed by the new generation); after a format change, audio too.
        restartDecoding(pipeline)
        resetGeneration = keepsVideoDecoder ? pipeline.generation : nil
    }

    /// docs/architecture/modules.md#enabling-and-disabling: the registered components changed; replaces the video decoder,
    /// and the audio output or decoder, where a load now would choose others, then decodes again from the position if
    /// any was replaced or `restarting`. Run in the pipeline's `PipelineCommandQueue`.
    /// - Throws: What fails the playback.
    func reselect(_ pipeline: MediaPipeline, restarting: Bool) async throws {
        var replaced = false
        if let video = pipeline.video {
            replaced = try await video.reselectDecoder(store.videoDecoderFactories)
        }
        if let audio = pipeline.audio {
            let factories = store.audioDecoderFactories
            let outputs = store.audioOutputFactories
            let allowed = pipeline.audioPassthrough
            if try await renewAudio(pipeline, { try await audio.reselect(passthrough: allowed, outputs: outputs, factories: factories) }) {
                replaced = true
            }
        }
        guard replaced || restarting else { return }
        restartDecoding(pipeline)
        resetGeneration = nil
    }

    /// docs/architecture/rendering.md#frame-graph: the output may differ, and the frames start over, unless a newer
    /// generation (a seek) than `rebuild.generation` already starts on the new chain; the display follows the output
    /// before the stage pulls on.
    private func frameGraphRebuilt(_ pipeline: MediaPipeline, _ rebuild: FrameGraphRebuild) {
        if rebuild.generation == pipeline.generation {
            FlowLog.engine.publish(.default, "frame graph rebuilt (\(rebuild.reason)); decoding again from the position")
            restartDecoding(pipeline)
            resetGeneration = nil
        } else {
            FlowLog.engine.publish(.default, "frame graph rebuilt (\(rebuild.reason)); a newer generation starts on it")
            setSource(pipeline)
        }
    }

    private func replaceVideoDecoder(_ pipeline: MediaPipeline, reason: String) async throws -> Bool {
        guard let video = pipeline.video else { return false }
        return try await video.replaceDecoder(store.videoDecoderFactories, reason: reason)
    }

    /// Runs `renew` (a new audio decoder); if it throws and video can play alone, drops the audio track instead
    /// (docs/codecs.md#playback-rules) and returns `false`.
    private func renewAudio(_ pipeline: MediaPipeline, _ renew: () async throws -> Bool) async throws -> Bool {
        do {
            return try await renew()
        } catch where pipeline.video != nil {
            FlowLog.engine.failure(.error, "audio disabled", error)
            return false
        }
    }
}
