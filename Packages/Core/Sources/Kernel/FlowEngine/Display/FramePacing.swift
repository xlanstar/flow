public import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI

/// `refreshes` (p) refreshes of the display's top rate per `frames` (q) frames, which plays the video at `speed` (c)
/// times its played frame rate.
@_spi(Benchmark) public struct DisplayCadence: Equatable, Sendable {
    let refreshes: Int
    let frames: Int
    let speed: Double
    /// The display's top refresh rate (R), whose refreshes the cadence counts.
    let refreshRate: Double
    /// The content's (F); its frames last `refreshes / frames` refreshes.
    let frameRate: FrameRate
    /// `playback.rate` (r) the cadence was planned for.
    let rate: Double

    public init(refreshes: Int, frames: Int, speed: Double, refreshRate: Double, frameRate: FrameRate, rate: Double) {
        self.refreshes = refreshes
        self.frames = frames
        self.speed = speed
        self.refreshRate = refreshRate
        self.frameRate = frameRate
        self.rate = rate
    }

    /// Media nanoseconds per refresh (V): a frame's duration over `refreshes / frames`.
    var mediaPerRefresh: Double {
        1e9 * Double(frameRate.denominator) * Double(frames) / (Double(frameRate.numerator) * Double(refreshes))
    }
}

/// Refresh cadence for content on a display (docs/architecture/engine.md#clock-and-av-sync); the presenter only applies it.
enum FramePacing {
    struct Plan: Equatable, Sendable {
        let range: FrameRateRange
        /// `nil` for `VideoSync.audio`, an unknown frame rate, or content no cadence fits within 1%.
        let cadence: DisplayCadence?
        /// Until a load or seek restarts playback: the display's full range at its top rate, so the first frame waits
        /// less for a vsync and reaches the screen sooner (PERF-02).
        let restartRange: FrameRateRange
    }

    /// Paces the played frame rate, `frameRate` × `rate`; `frameRate` is `StreamSpec.pacingRate`, the grid frames fall
    /// on (soft telecine's field rate, so its 3:2 frames show 3 and 2 refreshes at 60 Hz). With `VideoSync.displayResample`, a cadence of whole or half
    /// refreshes per frame (q ∈ {1, 2}, preferring 1) within 1% of that rate: at whole refreshes the link runs at the top
    /// rate divided by them, so the Render thread wakes once per frame; at half refreshes, the full range at the top
    /// rate. Without a cadence, `audioRange`.
    static func plan(frameRate: FrameRate?, rate: Double, refreshRates: ClosedRange<Double>, sync: VideoSync) -> Plan {
        let top = refreshRates.upperBound
        let full = FrameRateRange(minimum: refreshRates.lowerBound, maximum: top, preferred: top)
        let played = frameRate.map { $0.perSecond * rate }
        guard sync == .displayResample, let frameRate, let cadence = cadence(for: frameRate, rate: rate, refreshRate: top) else {
            return Plan(range: audioRange(for: played, refreshRates: refreshRates), cadence: nil, restartRange: full)
        }
        guard cadence.frames == 1 else {
            return Plan(range: full, cadence: cadence, restartRange: full)
        }
        let paced = top / Double(cadence.refreshes)
        return Plan(range: FrameRateRange(minimum: paced, maximum: top, preferred: paced), cadence: cadence, restartRange: full)
    }

    private static func cadence(for frameRate: FrameRate, rate: Double, refreshRate: Double) -> DisplayCadence? {
        let played = frameRate.perSecond * rate
        guard played > 0 else { return nil }
        for frames in 1...2 {
            let refreshes = (Double(frames) * refreshRate / played).rounded()
            guard refreshes >= Double(frames) else { continue }
            let speed = Double(frames) * refreshRate / refreshes / played
            if abs(speed - 1) <= 0.01 {
                return DisplayCadence(
                    refreshes: Int(refreshes), frames: frames, speed: speed, refreshRate: refreshRate, frameRate: frameRate, rate: rate
                )
            }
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
