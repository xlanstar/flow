public import FlowMedia

/// A track of the loaded media in `playback.tracks` (an mpv `track-list` entry; docs/properties.md#playback).
// Encodable only, for MCP: decoding is never needed and costs binary size.
public struct PlayerTrack: Sendable, Equatable, Encodable {
    public enum Kind: String, Sendable, Hashable, Encodable {
        case video
        case audio
        case subtitle
    }

    public var kind: Kind
    /// 1-based among the media's tracks of `kind`, in container order; the subtitle track's is its `sub.track`.
    public var number: Int
    public var codec: CodecID
    /// BCP 47 or ISO 639 code from the container.
    public var language: String?
    public var title: String?
    /// Flagged default in the container.
    public var isDefault: Bool
    /// Playing: the video and audio tracks chosen at load, the subtitle track `sub.track` switched to.
    public var isSelected: Bool

    public init(
        kind: Kind,
        number: Int,
        codec: CodecID,
        language: String? = nil,
        title: String? = nil,
        isDefault: Bool = false,
        isSelected: Bool = false
    ) {
        self.kind = kind
        self.number = number
        self.codec = codec
        self.language = language
        self.title = title
        self.isDefault = isDefault
        self.isSelected = isSelected
    }
}
