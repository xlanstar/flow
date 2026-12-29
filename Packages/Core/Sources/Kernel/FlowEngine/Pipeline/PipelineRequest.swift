import FlowComponents
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import Foundation

/// Data-plane failure or audio output format change reported to the control plane, or a change of the control plane's
/// that replaces a part of the pipeline.
enum PipelineEvent: Sendable {
    /// The error's English description, and its `PlayerError.failureReason`.
    case demux(String, failureReason: String?)
    case videoDecode(String)
    /// `VideoDecoderError.resetRequired` in the given generation.
    case videoReset(Generation)
    case audioDecode(String)
    /// `AudioRenderSource.outputFormatDidChange()`.
    case audioOutputFormat
    /// `MediaPipeline.audioPassthrough` changed.
    case audioPassthrough
    case subtitleDecode(String)
    /// The Frame Graph was built again, e.g. without a segment that failed.
    case frameGraphRebuilt(FrameGraphRebuild)
}

/// `ComponentStore` snapshot and settings for building one pipeline off the main actor (`MediaPipelineBuilder`).
struct PipelineRequest: Sendable {
    var url: URL
    /// `LoadRequest.start`; zero is the start of the media.
    var start: MediaTime
    var mediaSources: [any MediaSourceFactory]
    var demuxers: [any DemuxerFactory]
    var videoDecoders: [any VideoDecoderFactory]
    var audioDecoders: [any AudioDecoderFactory]
    var audioOutputs: [any AudioOutputFactory]
    /// `audio.passthrough` on and `playback.rate` 1 (docs/architecture/audio.md#passthrough).
    var audioPassthrough: Bool
    var subtitles: SubtitleFactories
    /// The subtitle track that plays first.
    var subtitleTrack: SubtitleTrackChoice
    /// `sub.delay`, `sub.scale`, `sub.pos` at load, so the first overlays already follow them.
    var subtitleAdjustment: SubtitleAdjustment
    /// The display's layouts (`PlayerSession.acceptedPixelFormats(display:)`): the decoder's `accepting` without a Frame
    /// Graph, what the last segment must output with one (`FramePlan.decoderFormats`); empty without a display, so
    /// video is not decoded.
    var acceptedPixelFormats: Set<VideoPixelFormat>
    /// The display runtime's `maxFramesInFlight`.
    var displayFramesInFlight: Int
    /// Normalized `render.frame-nodes` entries; none without a Frame Graph.
    var frameNodes: [PropertyObject]
    var nodeTypes: [any NodeType]
    var frameRuntimes: [any FrameRuntime]
    var configuration: EngineConfiguration
    var hostClock: any HostClock
    var statistics: PlaybackStatistics
    var onEvent: @Sendable (PipelineEvent) -> Void
}

@MainActor
extension PipelineRequest {
    /// A snapshot of `store`'s factories.
    init(
        url: URL,
        start: MediaTime,
        store: ComponentStore,
        subtitleTrack: SubtitleTrackChoice,
        subtitleAdjustment: SubtitleAdjustment,
        audioPassthrough: Bool,
        displayRuntime: (any DisplayRuntime)?,
        acceptedPixelFormats: Set<VideoPixelFormat>,
        displayFramesInFlight: Int,
        frameNodes: [PropertyObject],
        configuration: EngineConfiguration,
        hostClock: any HostClock,
        statistics: PlaybackStatistics,
        onEvent: @escaping @Sendable (PipelineEvent) -> Void
    ) {
        self.init(
            url: url,
            start: start,
            mediaSources: store.mediaSourceFactories,
            demuxers: store.demuxerFactories,
            videoDecoders: store.videoDecoderFactories,
            audioDecoders: store.audioDecoderFactories,
            audioOutputs: store.audioOutputFactories,
            audioPassthrough: audioPassthrough,
            subtitles: SubtitleFactories(store, display: displayRuntime),
            subtitleTrack: subtitleTrack,
            subtitleAdjustment: subtitleAdjustment,
            acceptedPixelFormats: acceptedPixelFormats,
            displayFramesInFlight: displayFramesInFlight,
            frameNodes: frameNodes,
            nodeTypes: store.nodeTypes,
            frameRuntimes: store.frameRuntimes,
            configuration: configuration,
            hostClock: hostClock,
            statistics: statistics,
            onEvent: onEvent
        )
    }
}

/// `ComponentStore` snapshot of the subtitle factories.
struct SubtitleFactories: Sendable {
    var decoders: [any SubtitleDecoderFactory]
    var renderers: [any SubtitleRendererFactory]

    /// `display`: the runtime paired with the presenter (`DisplayOutput.runtime`), `nil` without one. A runtime without the `overlay` step draws no
    /// subtitles, so there is no renderer (docs/architecture/rendering.md#runtime-interface).
    @MainActor
    init(_ store: ComponentStore, display: (any DisplayRuntime)?) {
        decoders = store.subtitleDecoderFactories
        renderers = display?.supportedSteps.contains(.overlay) == false ? [] : store.subtitleRendererFactories
    }
}

/// Which subtitle track a pipeline plays first.
enum SubtitleTrackChoice: Sendable {
    /// By `EngineConfiguration.subtitleLanguages`, then the default flag (docs/architecture/subtitles.md#track-selection).
    case defaultTrack
    /// `sub.track` of the media opened again; `nil` plays none.
    case number(Int?)
}
