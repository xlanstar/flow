/// A kind of component the engine chooses; `FlowEngine` codes the `PlayerError` by it when every candidate fails.
public enum ComponentKind: String, Sendable, Hashable, CaseIterable, CustomStringConvertible {
    case mediaSource = "media source"
    case demuxer
    case videoDecoder = "video decoder"
    case audioDecoder = "audio decoder"
    case audioOutput = "audio output"
    case subtitleDecoder = "subtitle decoder"
    case subtitleRenderer = "subtitle renderer"
    case presenter
    case displayRuntime = "display runtime"
    case imageRenderer = "image renderer"

    /// What video playback needs (docs/architecture/modules.md#module-model); the rest only drop a track or a feature.
    public static let required: [ComponentKind] = [.mediaSource, .demuxer, .videoDecoder, .presenter, .displayRuntime]

    public var description: String { rawValue }
}
