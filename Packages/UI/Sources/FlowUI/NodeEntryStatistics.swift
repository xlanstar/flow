/// What playback reports for an entry of `render.frame-nodes` or `render.display-nodes`, shown in its row of the
/// Processing page; from `PlayerStatistics` (`ProcessingPipeline`).
struct NodeEntryStatistics: Equatable {
    /// The entry's type as playback reported it: the list may have changed since.
    var type: String?
    /// Hooks playback offered its Display Graph nodes at, once each, e.g. `main`; empty if it made none.
    var hooks: [String] = []
    /// Any of its nodes changes the picture: those left out beside it are steps this video does not need.
    var isRunning = false
    /// Wall-clock time per frame of its Frame Graph segment.
    var timePerFrame: Duration?
    /// GPU time of its Display Graph passes per frame, each a mean since the plan was built; `nil` before one is measured.
    var gpuTimePerFrame: Duration?
    /// Frames per second it outputs when it changes the frame rate, e.g. after interpolation.
    var retimedFrameRate: Double?
    /// Why playback leaves it, or some of its nodes, out, once each, e.g. a shader that does not compile; not translated,
    /// as the engine reports it. Not the user's bypass.
    var skipReasons: [String] = []
    /// Why playback bypassed it while running, e.g. its passes took longer than a frame shows; not translated.
    var bypassReason: String?
}
