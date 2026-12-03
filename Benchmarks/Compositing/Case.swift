import AVFoundation
import Foundation

/// One measured configuration.
struct Case {
    var format: OSType
    /// Frame size in pixels; `nil` for the view's backing size (a Graph output drawn at drawable size).
    var size: CGSize?
    var fps: Double
    var color: ColorTags
    var overlay: Overlay
    var timing: Timing

    enum Overlay: String {
        case none
        /// A half-transparent black layer with text, like the control bar without a material.
        case translucent
        /// `NSVisualEffectView` (blur material).
        case material
        /// A gradient layer at opacity 0, as a hidden header.
        case hidden
        /// SwiftUI over the video, as Flow's player: hidden gradient header and control bar, black background.
        case swiftui
    }

    enum Timing: String {
        /// `CADisplayLink` on the main thread enqueues each due frame with `DisplayImmediately`.
        case immediate
        /// Frames carry PTS and the layer's `controlTimebase` schedules them.
        case timebase
    }
}

struct Result {
    var label: String
    var status: String
    var frames: Int = 0
    var dropped: Int = 0
    var optimized: Int = 0
    var delay: Double = 0
    var windowServerGPU: Double = 0
    var probeGPU: Double = 0
    var probeCPU: Double = 0
    var footprintMB: Double = 0
    /// The screen's current EDR headroom; above 1 while something on it shows HDR.
    var headroom: Double = 1
    /// Every Metal client, and the busiest besides WindowServer and the probe.
    var totalGPU: Double = 0
    var others = ""

    static let header = [
        "case", "status", "frames", "dropped", "optimized", "delay ms/frame", "WindowServer GPU %", "probe GPU %", "probe CPU %",
        "footprint MB", "headroom", "all GPU %", "other clients",
    ].joined(separator: " | ")

    mutating func add(metrics start: AVVideoPerformanceMetrics?, _ end: AVVideoPerformanceMetrics?) {
        guard let start, let end else { return }
        frames = end.totalNumberOfFrames - start.totalNumberOfFrames
        dropped = end.numberOfDroppedFrames - start.numberOfDroppedFrames
        optimized = end.numberOfFramesDisplayedUsingOptimizedCompositing - start.numberOfFramesDisplayedUsingOptimizedCompositing
        delay = end.totalAccumulatedFrameDelay - start.totalAccumulatedFrameDelay
    }

    mutating func add(gpu: GPUDelta) {
        windowServerGPU = gpu.windowServer
        probeGPU = gpu.percent([getpid()])
        totalGPU = gpu.all
        others = gpu.others(excluding: [getpid()])
    }

    var row: String {
        let perFrame = frames > 0 ? delay * 1000 / Double(frames) : 0
        return [
            label, status, "\(frames)", "\(dropped)", "\(optimized)", String(format: "%.2f", perFrame),
            String(format: "%.2f", windowServerGPU), String(format: "%.2f", probeGPU), String(format: "%.1f", probeCPU),
            String(format: "%.0f", footprintMB), String(format: "%.2f", headroom),
            String(format: "%.2f", totalGPU), others,
        ].joined(separator: " | ")
    }
}
