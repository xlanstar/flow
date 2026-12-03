/// IDs of the implementations chosen for the current media (`PlayerStatistics.components`).
public struct ActiveComponents: Sendable, Equatable {
    public var mediaSource: String?
    public var demuxer: String?
    public var videoDecoder: String?
    public var audioDecoder: String?
    public var audioOutput: String?
    public var presenter: String?
    public var displayRuntime: String?
    /// The subtitle track's; `nil` while subtitles are off.
    public var subtitleDecoder: String?
    public var subtitleRenderer: String?

    public init() {}
}
