import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI

/// `refreshes` (p) refreshes of the display's top rate per `frames` (q) frames, which plays the video at `speed` (c)
/// times its played frame rate.
struct DisplayCadence: Equatable, Sendable {
    let refreshes: Int
    let frames: Int
    let speed: Double
}

/// Refresh cadence for content on a display (docs/architecture/engine.md#時鐘與-av-同步); the presenter only applies it.
enum FramePacing {
    struct Plan: Equatable, Sendable {
        let range: FrameRateRange
        /// `nil` for `VideoSync.audio`, an unknown frame rate, or content no cadence fits within 1%.
        let cadence: DisplayCadence?
    }

    /// Paces the played frame rate, `frameRate` × `rate`. With `VideoSync.displayResample`, a cadence of whole or half
    /// refreshes per frame (q ∈ {1, 2}, preferring 1) within 1% of that rate: at whole refreshes the link runs at the top
    /// rate divided by them, so the Render thread wakes once per frame; at half refreshes, the full range at the top
    /// rate. Without a cadence, `audioRange`.
    static func plan(frameRate: FrameRate?, rate: Double, refreshRates: ClosedRange<Double>, sync: VideoSync) -> Plan {
        let top = refreshRates.upperBound
        let played = frameRate.map { $0.perSecond * rate }
        guard sync == .displayResample, let played, let cadence = cadence(for: played, refreshRate: top) else {
            return Plan(range: audioRange(for: played, refreshRates: refreshRates), cadence: nil)
        }
        guard cadence.frames == 1 else {
            return Plan(range: FrameRateRange(minimum: refreshRates.lowerBound, maximum: top, preferred: top), cadence: cadence)
        }
        let paced = top / Double(cadence.refreshes)
        return Plan(range: FrameRateRange(minimum: paced, maximum: top, preferred: paced), cadence: cadence)
    }

    private static func cadence(for played: Double, refreshRate: Double) -> DisplayCadence? {
        guard played > 0 else { return nil }
        for frames in 1...2 {
            let refreshes = (Double(frames) * refreshRate / played).rounded()
            guard refreshes >= Double(frames) else { continue }
            let speed = Double(frames) * refreshRate / refreshes / played
            if abs(speed - 1) <= 0.01 { return DisplayCadence(refreshes: Int(refreshes), frames: frames, speed: speed) }
        }
        return nil
    }

    /// The played rate when the display's top rate is an integer multiple of it within 1% (24p on 120 Hz, 30p on
    /// 60 Hz), so every frame gets the same number of refreshes and the Render thread wakes once per frame; otherwise
    /// the display's full range at its top rate.
    private static func audioRange(for played: Double?, refreshRates: ClosedRange<Double>) -> FrameRateRange {
        let top = refreshRates.upperBound
        let full = FrameRateRange(minimum: refreshRates.lowerBound, maximum: top, preferred: top)
        guard let fps = played, fps > 0, fps <= top else { return full }
        let multiple = (top / fps).rounded()
        guard abs(top - multiple * fps) <= top * 0.01 else { return full }
        return FrameRateRange(minimum: fps, maximum: top, preferred: fps)
    }
}
