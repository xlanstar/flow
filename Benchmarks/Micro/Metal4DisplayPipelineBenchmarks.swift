import Benchmark
import CoreVideo
import FlowDiagnostics
import FlowGraph
import FlowMedia
@_spi(Benchmark) import FlowMetal
import FlowModuleAPI
import Metal

func metalDisplayPipelineBenchmarks() {
    // Needs a Metal 4 GPU; registered only where there is one.
    guard MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) == true else { return }

    // Render thread per frame: the PERF-01 source drawn into its 1080p target, from slot and texture lookup to commit.
    // Each sample starts with the GPU idle and its feedback handled, as at 60 Hz where the previous frame finished long
    // before the next vsync; so the frame never skips and no Metal thread runs while measuring. Metal allocates inside
    // encoding and commit, which the Render thread allows (docs/architecture/engine.md#thread-classes).
    renderBenchmark("Metal4DisplayPipeline.render", overlay: false)
    // With subtitles: the plan blends an overlay, whose BGRA surface the pipeline also samples.
    renderBenchmark("Metal4DisplayPipeline.render.overlay", overlay: true)
    // Into a presenter that, like `MetalLayerPresenter`, reports no completion: GPU time is sampled, so 15 frames in 16
    // commit without a feedback handler (p90) and every 16th with one.
    renderBenchmark("Metal4DisplayPipeline.render.sampled", overlay: false, sampled: true)
    // Multi-pass: an `InvertNode` at `main`, so three passes (the picture to `MAIN`, the node, `scale` to the target) and
    // the plan's textures, as in `play-1080p24-h264-invert-node`.
    renderBenchmark("Metal4DisplayPipeline.render.node", overlay: false, node: { try InvertNode() })
    // The same while the statistics are read: every frame also times each pass (docs/architecture/rendering.md#displayruntime).
    renderBenchmark("Metal4DisplayPipeline.render.node.timed", overlay: false, node: { try InvertNode() }, timed: true)
    // The abstraction tax of a third-party node (docs/benchmark.md#abstraction-tax): the same, the node being the test module's
    // `invert` behind the C ABI, loaded from a .flowmodule as Flow loads one.
    renderBenchmark("Metal4DisplayPipeline.render.node.cABI", overlay: false, node: SyntheticModuleBundle.invertNode)
}

private func renderBenchmark(
    _ name: String,
    overlay: Bool,
    sampled: Bool = false,
    node: (@MainActor @Sendable () throws -> any ShaderNode)? = nil,
    timed: Bool = false
) {
    let holder = RenderFixtureHolder()
    Benchmark(
        name,
        configuration: exactAllocationConfiguration(.one),
        closure: { benchmark in
            guard let fixture = holder.fixture else { return benchmark.error("no fixture") }
            fixture.waitUntilIdle()
            if timed { fixture.readStatistics() }
            let skipped = fixture.skipped
            benchmark.measure {
                for _ in benchmark.scaledIterations {
                    fixture.render()
                }
            }
            if fixture.skipped != skipped { benchmark.error("frame skipped") }
        },
        // On the main actor, as the player compiles: the C ABI calls a node's `configure` and `residency_set` there.
        setup: { try await MainActor.run { holder.fixture = try RenderFixture(overlay: overlay, sampled: sampled, node: node?()) } },
        teardown: {
            holder.fixture?.waitUntilIdle()
            holder.fixture = nil
        }
    )
}

/// Built once per run in `setup`: creating the runtime compiles the display pipeline.
// @unchecked Sendable: `setup` sets it on the main actor; `closure` and `teardown` read it after, never at once.
private final class RenderFixtureHolder: @unchecked Sendable {
    var fixture: RenderFixture?
}

private final class RenderFixture {
    /// Rotated like a decoder's surface pool; all cached after warm-up.
    static let poolSize = 3

    private enum Target {
        /// The runtime, the presenter, and the connection that owns the GPU resources the pipeline draws with.
        case offscreen(Metal4DisplayRuntime, OffscreenPresenter, any DisplayConnection, any DisplayPipeline)
        case sampled(SampledRenderProbe)
    }

    private let target: Target
    private let frames: [VideoFrame]
    /// Drawn over every frame, if any; one overlay held across frames, as a subtitle line is.
    private let overlay: OverlayFrame?
    private var next = 0

    init(overlay: Bool, sampled: Bool, node: (any ShaderNode)?) throws {
        var input = perf01DisplayGraphInput
        input.overlay = overlay
        let nodes = node.map { DisplayNodes(runtime: Metal4DisplayRuntime.runtimeID, nodes: [$0]) }
        let compiled = try DisplayGraph.compile(input, nodes: nodes)
        let plan = compiled.plan
        if sampled {
            target = try .sampled(SampledRenderProbe(plan))
        } else {
            let runtime = try Metal4DisplayRuntime()
            let presenter = OffscreenPresenter(size: plan.output.size, pixelFormat: plan.output.pixelFormat)
            let connection = try runtime.connect(presenter)
            target = try .offscreen(runtime, presenter, connection, connection.makePipeline(plan, nodes: compiled.nodes, states: compiled.states))
        }
        let overlayTarget = OverlayTarget(size: plan.output.size, video: plan.geometry.destination)
        self.overlay = overlay ? OverlayFrame(
            image: makePixelBuffer(width: 1280, height: 144, format: kCVPixelFormatType_32BGRA),
            rect: PixelRect(x: 320, y: 900, width: 1280, height: 144),
            target: overlayTarget
        ) : nil
        frames = (0..<Self.poolSize).map { index in
            VideoFrame(
                pixelBuffer: makePixelBuffer(
                    width: input.source.size.width,
                    height: input.source.size.height,
                    format: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                ),
                pts: MediaTime(value: Int64(index), timescale: 60),
                duration: MediaTime(value: 1, timescale: 60),
                color: input.source.color,
                geometry: input.source.geometry,
                generation: 1
            )
        }
        // The first frame on each surface creates its textures and makes them resident, as when playback starts.
        for _ in frames {
            render()
            waitUntilIdle()
        }
    }

    /// Frames `render` dropped (no free slot, unsupported frame); stays 0. Unread, so frames are timed as when nobody
    /// reads the statistics.
    var skipped: UInt64 {
        switch target {
        case .offscreen(_, _, let connection, _): unreadFramesSkipped(connection) ?? 0
        case .sampled(let probe): probe.framesSkipped
        }
    }

    /// Reads the statistics, as the OSD does: frames after it time each pass.
    func readStatistics() {
        if case .offscreen(_, _, let connection, _) = target { _ = connection.statistics }
    }

    private static let vsync = VSyncTiming(targetTime: HostTime(nanoseconds: 0), presentationTime: HostTime(nanoseconds: 0), interval: 16_666_667)

    func render() {
        switch target {
        case .offscreen(_, _, _, let pipeline): pipeline.render(frames[next], overlay: overlay, for: Self.vsync)
        case .sampled(let probe): probe.render(frames[next], overlay: overlay, for: Self.vsync)
        }
        next = (next + 1) % frames.count
    }

    func waitUntilIdle() {
        let idle = switch target {
        case .offscreen(_, let presenter, _, let pipeline): presenter.waitUntilIdle() && waitUntilPassesResolved(pipeline)
        case .sampled(let probe): probe.waitUntilIdle()
        }
        guard idle else { fatalError("GPU did not finish within the timeout") }
    }
}
