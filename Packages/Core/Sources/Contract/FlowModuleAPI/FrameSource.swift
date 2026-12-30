/// A stream of frames in the Frame Graph: the decoder's output is the root, and each runtime's segment wraps its upstream
/// as a new source. The core calls `next()` one call at a time, and `reset` only between them
/// (docs/architecture/rendering.md#frame-graph), so a source needs no lock for state only they touch.
public protocol FrameSource: AnyObject, Sendable {
    var spec: StreamSpec { get }
    /// The next frame in increasing PTS; `nil` ends this generation.
    func next() async throws -> VideoFrame?
    /// Called by `FlowGraph` on seek or a parameter change; drops internal state.
    func reset()
    /// `reset()` for a generation that is not shown up to `landing` (nanoseconds): an output frame followed by one that
    /// starts before it may be any picture, with the right times. `nil`: every frame may be shown. Calls `reset()` by
    /// default.
    func reset(landing: Int64?)
}

extension FrameSource {
    public func reset(landing _: Int64?) {
        reset()
    }
}
