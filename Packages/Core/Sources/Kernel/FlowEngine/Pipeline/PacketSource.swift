import FlowMedia
public import FlowModuleAPI

/// Where the Demux thread reads packets: the demuxer and its media source, which the control plane cancels to stop a
/// read stalled on I/O (docs/architecture/engine.md#interruption).
// @unchecked: after `start` only the Demux thread calls the demuxer, but `cancel()`, which the contract allows anywhere.
@_spi(Benchmark) public struct PacketSource: @unchecked Sendable {
    private let source: (any MediaSource)?
    private let demuxer: any Demuxer

    /// - Parameter source: `nil` for Benchmarks' stub demuxers, which read nothing.
    public init(source: (any MediaSource)?, demuxer: any Demuxer) {
        self.source = source
        self.demuxer = demuxer
    }

    init(_ media: OpenedMedia) {
        self.init(source: media.source, demuxer: media.demuxer)
    }

    /// Demux thread.
    @inline(__always)
    func read() throws -> Packet? {
        try demuxer.readPacket()
    }

    /// `Demuxer.isSeekable`: otherwise `seek` must not be called.
    var isSeekable: Bool { demuxer.isSeekable }

    /// Demux thread.
    func seek(to time: MediaTime, mode: SeekMode) throws {
        try demuxer.seek(to: time, mode: mode)
    }

    /// Demux thread, or the control plane before it starts.
    func setEnabledTracks(_ indices: Set<Int>) {
        demuxer.setEnabledTracks(indices)
    }

    /// Any thread: a blocked read or seek returns soon and throws, and so do later ones.
    func cancel() {
        // The demuxer first: a read the source then cuts short finds it cancelled, not at the end of the stream.
        demuxer.cancel()
        source?.cancel()
    }
}
