/// A stream of frames in the Frame Graph: the decoder's output is the root, and each runtime's segment wraps its upstream
/// as a new source. The core calls `next()` one call at a time, and `reset()` only between them
/// (docs/architecture/rendering.md#frame-graph), so a source needs no lock for state only they touch.
public protocol FrameSource: AnyObject, Sendable {
    var spec: StreamSpec { get }
    /// The next frame in increasing PTS; `nil` ends this generation.
    func next() async throws -> VideoFrame?
    /// Called by `FlowGraph` on seek or a parameter change; drops internal state.
    func reset()
}
