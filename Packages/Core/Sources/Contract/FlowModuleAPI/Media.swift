public import FlowMedia
public import Foundation

/// Random-access byte source (local file, network share).
///
/// Opened in two phases: the factory's `open`, then `connect()`, where I/O that can stall starts. Reads run on the Demux
/// thread and may block on I/O.
public protocol MediaSource: Sendable {
    var url: URL { get }
    /// Valid after `connect()`.
    var isSeekable: Bool { get }
    /// Total size; `nil` if unknown (live). Valid after `connect()`.
    var length: Int64? { get }
    /// Control plane, once, before any other call but `cancel()`: blocks until the media can be read, e.g. on a network
    /// request, which `cancel()` from another thread interrupts (docs/architecture/engine.md#interruption). Throws if the media
    /// cannot be opened, so the next factory tries.
    func connect() throws
    /// Reads up to `buffer.count` bytes at `offset`; returns the count, 0 at end of file.
    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int
    /// Any thread: makes a `connect` or `read` blocked on I/O return soon and every later one throw, so stopping or
    /// replacing the media never waits for a stalled network (docs/architecture/engine.md#interruption). Cannot be undone.
    func cancel()
}

extension MediaSource {
    /// Does nothing: for sources that `open` makes ready, e.g. a local file.
    public func connect() {}

    /// Does nothing: for sources whose reads never block for long.
    public func cancel() {}
}

/// Opens `MediaSource`s for URL schemes it handles.
public protocol MediaSourceFactory: Sendable {
    var id: String { get }
    /// Lowercased URL schemes, e.g. `["file"]`.
    var schemes: Set<String> { get }
    /// Control plane. Leaves I/O that can stall, such as a network request, to `MediaSource.connect()`, which the core
    /// can interrupt. Throw to let the next factory try.
    func open(_ url: URL) throws -> any MediaSource
}

/// Implemented by the core; picks a registered `MediaSourceFactory` by URL scheme.
public protocol MediaOpener: Sendable {
    /// A connected source. May block on I/O, e.g. on the Demux thread for an HLS segment.
    func open(_ url: URL) throws -> any MediaSource
    /// Any thread: makes an `open` blocked on I/O return soon, cancels the sources it opened (`MediaSource.cancel()`), and
    /// makes every later open throw `CancellationError`, on which a demuxer stops as if cancelled. The core calls it while
    /// the demuxer is made, a demuxer from `Demuxer.cancel()` (docs/architecture/engine.md#interruption). Cannot be undone.
    func cancel()
}

extension MediaOpener {
    /// Does nothing: for openers whose opens never block for long.
    public func cancel() {}
}

/// Confidence that a demuxer handles a source; higher wins, ties keep registration order.
public struct ProbeScore: RawRepresentable, Sendable, Hashable, Comparable {
    public var rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public static let unsupported = ProbeScore(rawValue: 0)
    /// Matched by file extension only.
    public static let fileExtension = ProbeScore(rawValue: 50)
    /// Matched by content signature.
    public static let certain = ProbeScore(rawValue: 100)

    public static func < (lhs: ProbeScore, rhs: ProbeScore) -> Bool { lhs.rawValue < rhs.rawValue }
}

public protocol DemuxerFactory: Sendable {
    var id: String { get }
    /// Control plane. `.unsupported` if this demuxer cannot read `source`.
    func probe(_ source: any MediaSource) -> ProbeScore
    /// Control plane. `opener` serves demuxers that open further URLs (HLS playlists, segments).
    func make(_ source: any MediaSource, opener: any MediaOpener) throws -> any Demuxer
}

/// Container parser. After `make`, every method runs on the Demux thread.
public protocol Demuxer: AnyObject {
    /// Stable after `make`.
    var tracks: [Track] { get }
    /// Embedded files (fonts for subtitles); stable after `make`.
    var attachments: [Attachment] { get }
    /// Stable after `make`. `false` if `seek` cannot reposition: a live stream, or a source read by offset that is not
    /// seekable (`MediaSource.isSeekable`); the core then refuses seeks (docs/architecture/engine.md#state-machine-and-seeking).
    var isSeekable: Bool { get }
    /// Called before the first `readPacket`, and again on the Demux thread when the subtitle track changes; packets of
    /// other tracks need not be read or returned. A track enabled later delivers packets from the next `seek` on.
    func setEnabledTracks(_ indices: Set<Int>)
    /// Next packet in file order; `nil` at end of stream. Throw only for errors, which end the playback with an error.
    func readPacket() throws -> Packet?
    /// Repositions so the next packets start at the keyframe at or before `time` for every enabled track; enabled
    /// subtitle tracks also send again the packets still showing at that keyframe (docs/architecture/subtitles.md#subtitle-thread).
    /// The core trims or skips to `time` itself for `.exact`. Errors end the playback with an error.
    func seek(to time: MediaTime, mode: SeekMode) throws
    /// Any thread, also while the Demux thread is in `readPacket` or `seek`: makes them return soon and every later call
    /// throw. The core then cancels the demuxer's `MediaSource`, so a read it cuts short finds the demuxer cancelled; a
    /// demuxer cancels the sources it opened itself and its `MediaOpener`. Cannot be undone.
    func cancel()
}

extension Demuxer {
    public var attachments: [Attachment] { [] }
    /// `true`: for demuxers of seekable sources.
    public var isSeekable: Bool { true }
    /// Does nothing: for demuxers that block only in their `MediaSource`, which the core cancels.
    public func cancel() {}
}

/// A file embedded in the container, e.g. a font for subtitles (Matroska attachments).
public struct Attachment: Sendable {
    public var name: String
    public var mimeType: String?
    public var data: Data

    public init(name: String, mimeType: String?, data: Data) {
        self.name = name
        self.mimeType = mimeType
        self.data = data
    }
}
