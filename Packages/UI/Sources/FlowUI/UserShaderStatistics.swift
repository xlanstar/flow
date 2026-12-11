/// What playback reports for an entry of `render.display-nodes`, shown in its row of the Processing page; from
/// `PlayerStatistics` (`ProcessingPipeline`).
struct UserShaderStatistics: Equatable {
    /// A hook where playback leaves the entry's passes out.
    struct SkippedHook: Equatable {
        /// `Hook.description`, e.g. `plane(rgb)`.
        var hook: String
        /// Not translated, as the engine reports it, e.g. a hook this video lacks.
        var reason: String
    }

    /// The entry's type as playback reported it: the list may have changed since.
    var type: String
    /// Why the entry made no nodes, e.g. a shader that does not compile; not translated.
    var skipReason: String?
    var skippedHooks: [SkippedHook] = []
    /// GPU time of its passes per frame, each a mean since the plan was built; `nil` before one is measured.
    var gpuTimePerFrame: Duration?
    /// Why the player bypassed it while playing, e.g. its passes took longer than a frame shows; not translated.
    var bypassReason: String?
}
