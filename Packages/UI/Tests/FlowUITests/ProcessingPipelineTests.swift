@testable import FlowUI
import AppKit
import FlowMedia
import FlowPlayerAPI
import SwiftUI
import Testing

/// The Processing page's Pipeline section and the Preprocessing rows' measurements, from `PlayerStatistics`.
struct ProcessingPipelineTests {
    static let video = PlayerStatistics.Video(
        source: VideoFormat(codec: .h264, chromaFormat: .yuv420, chromaBitDepth: 8, size: PixelSize(width: 1920, height: 1080), frameRate: FrameRate(24)),
        pixelFormat: "nv12",
        isNativeLayout: true
    )

    /// Entries 0 and 1 run in one segment that doubles the rate, 2 was bypassed while playing, 3 is the user's bypass, 4
    /// failed to build; then a module's node with its GPU time, a user shader whose hook never fires, and one the player
    /// bypassed.
    static let statistics = PlayerStatistics(
        planPassCount: 3,
        video: video,
        frameSegments: [
            PlayerStatistics.FrameSegment(runtime: "vapoursynth", nodes: ["a", "b"], outputFrames: 4, time: 10_000_000, frameRate: FrameRate(48)),
            PlayerStatistics.FrameSegment(runtime: "mock", nodes: ["c"], bypassReason: "no frame within 1", outputFrames: 1, frameRate: FrameRate(48)),
        ],
        nodes: [
            PlayerStatistics.NodeStatus(id: "a", position: .frame(entry: 0), segment: 0),
            PlayerStatistics.NodeStatus(id: "b", position: .frame(entry: 1), segment: 0),
            PlayerStatistics.NodeStatus(id: "c", position: .frame(entry: 2), segment: 1, skippedReason: "no frame within 1"),
            PlayerStatistics.NodeStatus(id: "d", position: .frame(entry: 3), skippedReason: "bypassed"),
            PlayerStatistics.NodeStatus(id: "e", position: .frame(entry: 4), skippedReason: "Python exception"),
            PlayerStatistics.NodeStatus(id: "sharpen", position: .display(hook: "main", entry: nil), pass: 1, gpuFrames: 2, gpuTime: 1_000_000),
            PlayerStatistics.NodeStatus(
                id: "x.glsl#0@main", position: .display(hook: "main", entry: 0), type: "user-shader.x.glsl", skippedReason: "configure failed"
            ),
            PlayerStatistics.NodeStatus(
                id: "slow.glsl#0@main",
                position: .display(hook: "main", entry: 1),
                type: "user-shader.slow.glsl",
                bypassReason: "took 50.0 ms"
            ),
            PlayerStatistics.NodeStatus(id: "lanczos", position: .display(hook: "scale", entry: nil), skippedReason: "render.scale is not lanczos"),
        ]
    )

    @Test func segmentsHooksAndRowsFromStatistics() {
        let pipeline = ProcessingPipeline(Self.statistics) { $0 == 3 }
        #expect(pipeline.hasVideo)
        #expect(pipeline.segments == [
            ProcessingPipeline.Segment(runtime: "vapoursynth", nodes: ["a", "b"], timePerFrame: .microseconds(2500), retimedFrameRate: 48),
            ProcessingPipeline.Segment(runtime: "mock", nodes: ["c"], bypassReason: "no frame within 1"),
        ])
        #expect(pipeline.skippedEntries == [
            ProcessingPipeline.SkippedEntry(entry: 3, id: "d", reason: "bypassed", isUserBypass: true),
            ProcessingPipeline.SkippedEntry(entry: 4, id: "e", reason: "Python exception"),
        ])
        #expect(pipeline.hooks == [
            ProcessingPipeline.HookNodes(hook: "main", nodes: [
                ProcessingPipeline.DisplayNode(id: "sharpen", pass: 1, isInstance: false, gpuTimePerFrame: .microseconds(500)),
                ProcessingPipeline.DisplayNode(id: "x.glsl#0@main", skippedReason: "configure failed", isInstance: true),
                ProcessingPipeline.DisplayNode(id: "slow.glsl#0@main", isInstance: true, bypassReason: "took 50.0 ms"),
            ]),
            ProcessingPipeline.HookNodes(hook: "scale", nodes: [
                ProcessingPipeline.DisplayNode(id: "lanczos", skippedReason: "render.scale is not lanczos", isInstance: false),
            ]),
        ])
        let running = FrameNodeStatistics(timePerFrame: .microseconds(2500), retimedFrameRate: 48)
        #expect(pipeline.frameNodes == [
            running,
            running,
            FrameNodeStatistics(bypassReason: "no frame within 1"),
            FrameNodeStatistics(skipReason: "bypassed"),
            FrameNodeStatistics(skipReason: "Python exception"),
        ])
    }

    /// An entry's row of `render.display-nodes`: its passes' GPU time per frame, each hook where its passes are left
    /// out, once, why the player bypassed it, or why it made no nodes.
    @Test func displayEntryRowsFromStatistics() {
        var statistics = Self.statistics
        func node(_ id: String, _ hook: String?, _ entry: Int, _ type: String) -> PlayerStatistics.NodeStatus {
            PlayerStatistics.NodeStatus(id: id, position: .display(hook: hook, entry: entry), type: type)
        }
        var a0 = node("a.glsl#0@main", "main", 0, "a")
        (a0.pass, a0.gpuFrames, a0.gpuTime) = (1, 4, 4_000_000)
        var a1 = node("a.glsl#1@main", "main", 0, "a")
        (a1.pass, a1.gpuFrames, a1.gpuTime) = (2, 4, 2_000_000)
        var unmeasured = node("u.glsl#0@main", "main", 3, "u")
        unmeasured.pass = 3
        var rgb0 = node("b.glsl#0@plane(rgb)", "plane(rgb)", 1, "b")
        rgb0.skippedReason = "nv12 has no rgb plane"
        var rgb1 = node("b.glsl#1@plane(rgb)", "plane(rgb)", 1, "b")
        rgb1.skippedReason = "nv12 has no rgb plane"
        var linear = node("b.glsl#0@linear", "linear", 1, "b")
        linear.skippedReason = "linear is not available"
        var slow = node("slow.glsl#0@main", "main", 2, "slow")
        slow.bypassReason = "took 50.0 ms"
        var broken = node("broken", nil, 4, "broken")
        broken.skippedReason = "line 1: no //! directive"
        statistics.nodes = [a0, a1, unmeasured, rgb0, rgb1, linear, slow, broken]
        let pipeline = ProcessingPipeline(statistics)
        #expect(pipeline.displayEntries == [
            0: UserShaderStatistics(type: "a", gpuTimePerFrame: .microseconds(1500)),
            3: UserShaderStatistics(type: "u"),
            1: UserShaderStatistics(type: "b", skippedHooks: [
                UserShaderStatistics.SkippedHook(hook: "plane(rgb)", reason: "nv12 has no rgb plane"),
                UserShaderStatistics.SkippedHook(hook: "linear", reason: "linear is not available"),
            ]),
            2: UserShaderStatistics(type: "slow", bypassReason: "took 50.0 ms"),
            4: UserShaderStatistics(type: "broken", skipReason: "line 1: no //! directive"),
        ])
        #expect(pipeline.hooks.first?.nodes.first == ProcessingPipeline.DisplayNode(
            id: "a.glsl#0@main", pass: 1, isInstance: true, gpuTimePerFrame: .milliseconds(1)
        ))
        #expect(pipeline.hooks.last?.nodes.last == ProcessingPipeline.DisplayNode(
            id: "slow.glsl#0@main", isInstance: true, bypassReason: "took 50.0 ms"
        ))
    }

    /// A sampler's time is its pass's, which runs built-in steps too.
    @Test func samplerSharesItsPass() {
        var statistics = Self.statistics
        statistics.nodes = [
            PlayerStatistics.NodeStatus(
                id: "lanczos", position: .display(hook: "scale", entry: nil), pass: 2, gpuFrames: 2, gpuTime: 1_000_000, sharesPass: true
            ),
        ]
        #expect(ProcessingPipeline(statistics).hooks == [
            ProcessingPipeline.HookNodes(hook: "scale", nodes: [
                ProcessingPipeline.DisplayNode(id: "lanczos", pass: 2, isInstance: false, gpuTimePerFrame: .microseconds(500), sharesPass: true),
            ]),
        ])
    }

    /// A segment that keeps the rate it reads shows none; a bypassed one passes on what it read.
    @Test func retimedOnlyWhenTheRateChanges() {
        var statistics = Self.statistics
        statistics.frameSegments = [
            PlayerStatistics.FrameSegment(runtime: "mock", nodes: ["a"], bypassReason: "failed", frameRate: FrameRate(60)),
            PlayerStatistics.FrameSegment(runtime: "mock", nodes: ["b"], frameRate: FrameRate(24)),
        ]
        let pipeline = ProcessingPipeline(statistics)
        #expect(pipeline.segments.map(\.retimedFrameRate) == [nil, nil])
        #expect(pipeline.segments.map(\.timePerFrame) == [nil, nil], "No frames yet")
    }

    @Test func nothingWithoutVideo() {
        let pipeline = ProcessingPipeline(PlayerStatistics())
        #expect(pipeline == ProcessingPipeline())
        #expect(!pipeline.hasVideo)
    }

    /// The section lays out with every kind of row, with only built-in steps, and without video.
    @Test(arguments: [statistics, PlayerStatistics(video: video), PlayerStatistics()])
    @MainActor func sectionLaysOut(_ statistics: PlayerStatistics) {
        let section = ProcessingPipelineSection(pipeline: ProcessingPipeline(statistics))
        let host = NSHostingView(rootView: Form { section }.formStyle(.grouped))
        host.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.height > 0)
    }
}
