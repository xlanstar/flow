public import FlowMedia

/// Compressed access unit from a `Demuxer`.
///
/// `bytes` stay valid while `owner` is alive, so decoders can wrap them without copying: retain `owner` in the wrapper
/// (e.g. a `CMBlockBuffer` custom block source) and release it when the wrapper goes away.
// Unsafe pointers are not Sendable; `bytes` are immutable and kept alive by `owner`.
// Fields are ordered and sized to pack: the packet ring copies every packet (Micro `PacketQueue.pushPop`).
public struct Packet: @unchecked Sendable {
    public let trackIndex: Int
    public let pts: MediaTime?
    public let dts: MediaTime?
    public let duration: MediaTime?
    public let isKeyframe: Bool
    /// Decode for reference only and drop the output (e.g. frames or audio before an edit list's start).
    public let isDiscardable: Bool
    public let bytes: UnsafeRawBufferPointer
    /// Keeps `bytes` alive. Decoders may hold it past `decode` and release it on any thread (VideoToolbox releases on
    /// its own), so its `deinit` must be thread-safe.
    public let owner: any AnyObject & Sendable
    /// Audio sample frames to drop from the decoded output (encoder delay, padding).
    public let trim: SampleTrim
    /// Zeroed bytes readable after `bytes`. Decoders that read ahead (libavcodec needs 64) copy packets with fewer.
    public let padding: Int32
    /// Seek generation; stamped by the core when the packet leaves the Demux thread. Decoders copy it to their frames.
    public var generation: UInt32

    public init(
        trackIndex: Int,
        pts: MediaTime?,
        dts: MediaTime?,
        duration: MediaTime?,
        isKeyframe: Bool,
        isDiscardable: Bool = false,
        bytes: UnsafeRawBufferPointer,
        owner: any AnyObject & Sendable,
        trim: SampleTrim = .none,
        padding: Int32 = 0,
        generation: UInt32 = 0
    ) {
        self.trackIndex = trackIndex
        self.pts = pts
        self.dts = dts
        self.duration = duration
        self.isKeyframe = isKeyframe
        self.isDiscardable = isDiscardable
        self.bytes = bytes
        self.owner = owner
        self.trim = trim
        self.padding = padding
        self.generation = generation
    }
}

/// Sample frames of a packet's decoded audio that are not played, at the decoded sample rate.
public struct SampleTrim: Sendable, Equatable {
    /// Dropped from the start (e.g. AAC priming).
    public var start: Int32
    /// Dropped from the end (e.g. padding of the last packet).
    public var end: Int32

    public init(start: Int32 = 0, end: Int32 = 0) {
        self.start = start
        self.end = end
    }

    public static let none = SampleTrim()
}
