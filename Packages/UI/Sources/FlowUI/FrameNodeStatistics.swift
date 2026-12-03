/// What playback measured for an entry of `render.frame-nodes`, shown in its row of the Processing page; from
/// `PlayerStatistics` (`ProcessingPipeline`).
struct FrameNodeStatistics: Equatable {
    /// Wall-clock time per frame of its segment.
    var timePerFrame: Duration?
    /// Frames per second it outputs when it changes the frame rate, e.g. after interpolation.
    var retimedFrameRate: Double?
    /// Why playback skips it, e.g. a script error; not translated, as the engine reports it.
    var skipReason: String?
    /// Why playback bypassed it while running, e.g. no frame in time; not translated.
    var bypassReason: String?
}
