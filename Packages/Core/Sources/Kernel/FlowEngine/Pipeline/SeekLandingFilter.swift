import FlowMedia
public import FlowModuleAPI

/// Holds back the frames before the seek's landing (`SeekLanding`: exact seek and docs/architecture/engine.md#frame-stepping) and
/// writes the rest to `writer` (now `FrameQueueWriter`).
// @unchecked: `candidate` belongs to the producer side (decode thread or the decoder callback, or with a Frame Graph its
// pull task; never concurrent).
@_spi(Benchmark) public final class SeekLandingFilter<Writer: VideoFrameWriter>: VideoFrameWriter, @unchecked Sendable {
    let writer: Writer
    /// Latest frame the seek's landing holds (`SeekLanding.holds`), with that seek; shown before the next frame, or at
    /// the end, if the landing calls for it.
    private var candidate: (frame: VideoFrame, seek: SeekEpoch)?

    public init(writer: Writer) {
        self.writer = writer
    }

    /// A held frame is not among them.
    public var count: Int { writer.count }

    public var lowWater: Int { writer.lowWater }

    /// Writes `frame` unless it lies before the landing.
    // Inlined into `VideoFrameSink.push`, as it was before the landing had its own stage.
    @inline(__always)
    public func push(_ frame: VideoFrame, seek: SeekEpoch) {
        // Skipped for a keyframe seek and plain playback: converting the PTS costs more than the rest.
        if seek.landing.selectsFrame {
            let pts = frame.pts.nanoseconds
            if seek.landing.holds(pts, target: seek.target) {
                candidate = (frame, seek)
                // Left the decoder without reaching the queue, which may reopen the high water.
                writer.wakeProducer()
                return
            }
            if let held = candidate {
                candidate = nil
                if held.seek.generation == seek.generation, seek.landing.showsHeld(before: pts, target: seek.target) {
                    writer.push(held.frame, seek: seek)
                }
            }
        }
        writer.push(frame, seek: seek)
    }

    /// Writes a held frame when no later frame came (a target past the last frame, or `frameAfter` at the last frame),
    /// then ends the generation.
    public func finish(_ generation: Generation) {
        if let held = candidate {
            candidate = nil
            if held.seek.generation == generation { writer.push(held.frame, seek: held.seek) }
        }
        writer.finish(generation)
    }

    public func reset() {
        candidate = nil
        writer.reset()
    }

    public func wakeProducer() {
        writer.wakeProducer()
    }

    public func wakeProducerIfLow() {
        writer.wakeProducerIfLow()
    }
}
