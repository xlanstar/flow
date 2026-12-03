import FlowMedia
import FlowModuleAPI

/// Refresh cadence for content on a display (docs/architecture/engine.md#時鐘與-av-同步); the presenter only applies it.
enum FramePacing {
    /// The content rate when the display's top rate is an integer multiple of it within 1% (24p on 120 Hz, 30p on
    /// 60 Hz), so every frame gets the same number of refreshes and the Render thread wakes once per frame; otherwise
    /// the display's full range at its top rate.
    static func frameRateRange(for frameRate: FrameRate?, refreshRates: ClosedRange<Double>) -> FrameRateRange {
        let top = refreshRates.upperBound
        let full = FrameRateRange(minimum: refreshRates.lowerBound, maximum: top, preferred: top)
        guard let fps = frameRate?.perSecond, fps <= top else { return full }
        let multiple = (top / fps).rounded()
        guard abs(top - multiple * fps) <= top * 0.01 else { return full }
        return FrameRateRange(minimum: fps, maximum: top, preferred: fps)
    }
}
