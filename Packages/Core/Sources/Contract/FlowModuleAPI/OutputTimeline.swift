public import FlowMedia

/// An `AudioOutput`'s time line as its `AudioRenderSource` sees it: the sample time of each pull and when its first frame
/// is heard (docs/architecture/audio.md#render). Frames the output loses (restart, overload) or drops before they are heard
/// are lost from the source too, so its sample time jumps and the core re-anchors.
///
/// Audio render thread only: no locks or allocation.
public struct OutputTimeline: Sendable {
    @usableFromInline let sampleRate: Double
    /// Frames pulled from the source, plus the frames lost at each discontinuity.
    @usableFromInline var sourceTime: Int64 = 0
    @usableFromInline var expectedOutputTime: Int64?
    // The current buffer.
    @usableFromInline var cycleHost = HostTime(nanoseconds: 0)
    @usableFromInline var cycleLatency: Int64 = 0

    public init(sampleRate: Double) {
        self.sampleRate = sampleRate
    }

    /// A buffer of `frames` output frames starts at `hostTime`; `outputTime` is the output's sample time, `nil` if
    /// unknown; `latency` is nanoseconds until its first frame is heard.
    @inlinable @inline(__always)
    public mutating func begin(hostTime: HostTime, outputTime: Int64?, frames: Int, latency: Int64) {
        cycleHost = hostTime
        cycleLatency = latency
        guard let outputTime else {
            // Assumed continuous, so the next known time is not taken for a gap.
            expectedOutputTime? &+= Int64(frames)
            return
        }
        if let expectedOutputTime, outputTime != expectedOutputTime { sourceTime &+= max(outputTime &- expectedOutputTime, 1) }
        expectedOutputTime = outputTime &+ Int64(frames)
    }

    /// `frames` pulled frames are dropped before they are heard.
    @inlinable
    public mutating func skip(_ frames: Int) {
        sourceTime &+= Int64(frames)
    }

    /// The timestamp of a pull of `frames` frames, whose first is heard `latencyFrames` output frames into the buffer
    /// after its latency.
    @inlinable @inline(__always)
    public mutating func pull(frames: Int, latencyFrames: Double) -> AudioTimestamp {
        let timestamp = AudioTimestamp(
            hostTime: cycleHost, sampleTime: sourceTime, latency: cycleLatency &+ Int64(latencyFrames * 1e9 / sampleRate)
        )
        sourceTime &+= Int64(frames)
        return timestamp
    }
}
