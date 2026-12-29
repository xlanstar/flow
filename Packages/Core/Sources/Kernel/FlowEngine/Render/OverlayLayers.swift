import FlowModuleAPI

/// The overlays composited over the video, one field per layer, each chosen by display time from its `OverlayQueue`
/// (docs/architecture/subtitles.md#overlay-queue). Render thread only; allocation-free.
struct OverlayLayers {
    /// The subtitle track's; `nil` while none plays, so vsync does no overlay work.
    private var subtitles: OverlayQueue?
    private var subtitle = OverlaySelector()

    /// No layer has a queue.
    private(set) var isEmpty = true

    /// What to composite now.
    var frame: OverlayFrame? { subtitle.current?.frame }

    /// Draws subtitles from `queue` (`nil`: none); returns whether the picture may change.
    mutating func setSubtitles(_ queue: OverlayQueue?) -> Bool {
        guard queue !== subtitles else { return false }
        subtitles = queue
        isEmpty = queue == nil
        let shown = subtitle.current?.frame != nil
        subtitle.reset()
        // Without overlays the picture changes only if one was shown.
        return queue != nil || shown
    }

    /// Takes the overlays due at `time` (nanoseconds); returns whether any changed.
    mutating func select(time: Int64) -> Bool {
        guard let subtitles else { return false }
        return subtitle.select(from: subtitles, time: time)
    }

    mutating func removeAll() {
        subtitles = nil
        isEmpty = true
        subtitle.reset()
    }
}
