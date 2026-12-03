/// What playback reports for an entry of `render.user-shaders`, shown in its row of the Processing page; from
/// `PlayerStatistics` (`ProcessingPipeline`).
struct UserShaderStatistics: Equatable {
    /// A hook where playback leaves the shader's passes out.
    struct SkippedHook: Equatable {
        /// `Hook.description`, e.g. `plane(rgb)`.
        var hook: String
        /// Not translated, as the engine reports it, e.g. a hook this video lacks.
        var reason: String
    }

    var skippedHooks: [SkippedHook] = []
    /// GPU time of its passes per frame, each a mean since the plan was built; `nil` before one is measured.
    var gpuTimePerFrame: Duration?
    /// Why the player bypassed it while playing, e.g. its passes took longer than a frame shows; not translated.
    var bypassReason: String?
}
