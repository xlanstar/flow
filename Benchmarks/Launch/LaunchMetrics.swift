import Benchmark

/// Custom metrics (docs/benchmark.md#pause-first-frame-and-pacing); microseconds from the Flow process's creation unless noted.
/// Boundaries are `FlowSignpost` names.
enum LaunchMetrics {
    /// From `NSWorkspace.open` to process creation: LaunchServices.
    static let open = metric("openMicroseconds")
    /// Until the first `Activate`: dyld, static initializers, and `FlowApp.init`.
    static let activate = metric("activateMicroseconds")
    /// Until the last `Activate` ends: module activation.
    static let activateEnd = metric("activateEndMicroseconds")
    /// Until `Open`: AppKit hands over the file.
    static let openFile = metric("openFileMicroseconds")
    /// Until `Window`: SwiftUI puts the video view in a window.
    static let window = metric("windowMicroseconds")
    /// Length of `History`, the resume point lookup before `Load`; not from process creation.
    static let history = metric("historyMicroseconds")
    /// Until `Load` begins: AppKit, the window, and handing over the file.
    static let load = metric("loadMicroseconds")
    /// Until the first `Render` begins.
    static let firstRender = metric("firstRenderMicroseconds")
    /// Until the first `Present`: the first frame on screen; PERF-02 budget.
    static let firstFrame = metric("firstFrameMicroseconds")
    /// Until `Load` ends: `playbackRestart`, including `AudioStart`.
    static let restart = metric("restartMicroseconds")

    static let all = [open, activate, activateEnd, openFile, window, history, load, firstRender, firstFrame, restart]

    /// Only budgets in `Thresholds/` are checked, at p90 (docs/benchmark.md#baseline-and-gates); unlisted metrics would
    /// get ±5% by default.
    static var thresholds: [BenchmarkMetric: BenchmarkThresholds] {
        Dictionary(uniqueKeysWithValues: all.map { ($0, BenchmarkThresholds(absolute: [.p90: 0])) })
    }

    private static func metric(_ name: String) -> BenchmarkMetric {
        .custom(name, polarity: .prefersSmaller, useScalingFactor: false)
    }
}
