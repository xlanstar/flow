import Benchmark
import CoreVideo
@_spi(Benchmark) import FlowEngine
import FlowMedia
import FlowModuleAPI
import Synchronization

// Render thread per vsync while playing: frame selection, render dispatch, end checks, and pushing out the stall fallback.
// The pipeline and presenter are stubs, so this is Flow's own cost around `DisplayPipeline.render`.
func renderLoopBenchmarks() {
    // 60p: one new frame per vsync.
    renderLoopBenchmark("RenderLoop.vsync.steady", rate: 60, seconds: 1)
    // 23.976p (3:2 pulldown): a new frame on 2 of 5 vsyncs; the rest only select and check.
    renderLoopBenchmark("RenderLoop.vsync.pulldown", rate: 24_000, seconds: 1001)
    // 120p: two frames due per vsync, one dropped.
    renderLoopBenchmark("RenderLoop.vsync.drop", rate: 120, seconds: 1)
    // 25p on a 120 Hz display: not a whole multiple, so the display link stays at 120 Hz (`FramePacing`) and each frame
    // is selected over about 5 vsyncs; a new frame on 5 of 24.
    renderLoopBenchmark("RenderLoop.vsync.pulldown120", rate: 25, seconds: 1, interval: 8_333_333)
    // 23.976p with subtitles (as `play-1080p24-h264-movtext`): every vsync also selects the overlay due, every frame is
    // drawn with it, and it changes every half second.
    renderLoopBenchmark("RenderLoop.vsync.subtitles", rate: 24_000, seconds: 1001, overlayPeriod: 30)
    // Video decode fell behind: nothing due is queued, so every vsync finds the queue empty and publishes the growing lag.
    renderLoopBenchmark("RenderLoop.vsync.starved", rate: 60, seconds: 1, starved: true)
    // display-resample, 23.976p on 120 Hz: locked, every vsync takes the lattice's time; a new frame on 1 of 5.
    renderLoopBenchmark("RenderLoop.vsync.display", rate: 24_000, seconds: 1001, interval: 8_333_333, displayResample: true)
    // 60p from a Frame Graph: a task refills the queue, and the vsync that takes it to the low water resumes the task
    // (docs/architecture/rendering.md#frame-graph). The task runs alongside, so instructions are reported only.
    renderLoopBenchmark("RenderLoop.vsync.frameGraph", rate: 60, seconds: 1, frameGraph: true)

    // Vsync stalled (occluded window): every fallback consumes the 60p frames due over a stall interval without drawing.
    Benchmark("RenderLoop.catchUp", configuration: hotPathConfiguration(.kilo)) { benchmark in
        let host = ManualHostClock()
        let fixture = RenderLoopFixture(vsyncs: benchmark.scaledIterations.count * 3, rate: 60, seconds: 1, hostClock: host)
        defer { fixture.loop.detach() }
        let stall = fixture.loop.stallInterval
        fixture.vsync(0)
        benchmark.measure(keeping: fixture) {
            for index in benchmark.scaledIterations {
                host.set(HostTime(nanoseconds: UInt64(Int64(index + 1) * stall)))
                fixture.loop.catchUp()
            }
        }
    }
}

/// Content at `rate` frames per `seconds` seconds on a display refreshing every `interval` nanoseconds (60 Hz by default),
/// with media time equal to presentation host time.
/// - Parameters:
///   - overlayPeriod: Vsyncs between subtitle overlay changes; `nil` without subtitles.
///   - starved: Only the first frame is queued.
///   - frameGraph: A task fills the queue in batches, as the Frame Graph's does.
///   - displayResample: Paced at the content's cadence on a top rate of `interval`, the host driver starts the clock and
///     the display locks it before measuring; the vsyncs set a virtual host clock.
private func renderLoopBenchmark(
    _ name: String,
    rate: Int32,
    seconds: Int64,
    interval: Int64 = 16_666_667,
    overlayPeriod: Int? = nil,
    starved: Bool = false,
    frameGraph: Bool = false,
    displayResample: Bool = false
) {
    let configuration = hotPathConfiguration(.kilo, instructionsPercent: frameGraph ? nil : 1, besideTask: frameGraph)
    Benchmark(name, configuration: configuration) { benchmark in
        // Locking takes the grid's second to converge and the second's hold.
        let warmup = displayResample ? Int(3_000_000_000 / interval) : 0
        let vsyncs = benchmark.scaledIterations.count + 1 + warmup
        let fixture = RenderLoopFixture(
            vsyncs: starved ? 0 : vsyncs, rate: rate, seconds: seconds, interval: interval, overlayPeriod: overlayPeriod,
            frameGraph: frameGraph, displayResample: displayResample
        )
        defer { fixture.loop.detach() }
        // The first vsync shows the first frame, as after a load.
        fixture.vsync(0)
        precondition(!fixture.isLocked)
        guard displayResample else {
            benchmark.measure(keeping: fixture) {
                for index in benchmark.scaledIterations {
                    fixture.vsync(index + 1)
                }
            }
            return
        }
        for index in 0..<warmup {
            fixture.vsyncSettingClock(index + 1)
        }
        precondition(fixture.isLocked, "display-resample must be locked while measured")
        benchmark.measure(keeping: fixture) {
            for index in benchmark.scaledIterations {
                fixture.vsyncSettingClock(warmup + index + 1)
            }
        }
    }
}

/// A playing `RenderLoop` with its frames, and overlays if any, queued before measuring, so the producers are not
/// measured, unless a Frame Graph task refills it. Arms the stall fallback as playback does; the measuring thread never
/// runs its run loop, so it never fires.
private final class RenderLoopFixture {
    /// The Frame Graph task's batches: from the high water down to the low water. Wider than playback's, so the task
    /// refills before the vsyncs run the queue dry.
    private static let frameGraphHighWater = 192
    private static let frameGraphLowWater = 64

    let loop: RenderLoop
    private let shared = PlaybackAtomics(statistics: PlaybackStatistics())
    private let interval: Int64
    /// Set to each vsync's time, with display-resample.
    private let manualClock: ManualHostClock?
    private let queue: FrameQueue
    private let overlays: OverlayQueue?
    private let pixelBuffer = makePixelBuffer()
    private var refill: Task<Void, Never>?

    /// Queues the frames of `vsyncs` refresh intervals (at least one); with `overlayPeriod`, a new overlay every
    /// `overlayPeriod` vsyncs; with `frameGraph`, a task queues them in batches.
    init(
        vsyncs: Int,
        rate: Int32,
        seconds: Int64,
        interval: Int64 = 16_666_667,
        overlayPeriod: Int? = nil,
        frameGraph: Bool = false,
        displayResample: Bool = false,
        hostClock: any HostClock = SystemHostClock()
    ) {
        self.interval = interval
        manualClock = displayResample ? ManualHostClock() : nil
        // One spare frame: an empty queue is not playback.
        let count = Int(Int64(vsyncs) * interval * Int64(rate) / (seconds * 1_000_000_000)) + 2
        let frames = (0..<count).map { [pixelBuffer] in makeFrame(pixelBuffer, index: $0, rate: rate, seconds: seconds) }
        if frameGraph {
            let queue = FrameQueue(capacity: Self.frameGraphHighWater * 2, lowWater: Self.frameGraphLowWater)
            self.queue = queue
            refill = Task.detached(priority: .userInitiated) {
                var next = 0
                while next < frames.count, !Task.isCancelled {
                    await queue.waitForRefill(highWater: Self.frameGraphHighWater, lowWater: Self.frameGraphLowWater)
                    while queue.count < Self.frameGraphHighWater, next < frames.count {
                        _ = queue.push(frames[next])
                        next += 1
                    }
                }
            }
            while queue.count < Self.frameGraphHighWater {
                usleep(100)
            }
        } else {
            queue = FrameQueue(capacity: count)
            for frame in frames {
                _ = queue.push(frame)
            }
        }
        if let overlayPeriod {
            let count = vsyncs / overlayPeriod + 2
            let overlays = OverlayQueue(capacity: count)
            let images = (Self.makeOverlay(), Self.makeOverlay())
            for index in 0..<count {
                let frame = index.isMultiple(of: 2) ? images.0 : images.1
                overlays.push(OverlayEntry(start: Int64(index * overlayPeriod) * interval, frame: frame, serial: 0))
            }
            self.overlays = overlays
        } else {
            overlays = nil
        }
        // display-resample locks only a clock started in the generation, here by the host driver at the first vsync.
        let clock = PlaybackClock(
            hostClock: manualClock ?? hostClock,
            anchor: ClockAnchor(hostTime: HostTime(nanoseconds: 0), media: 0, rate: displayResample ? 0 : 1)
        )
        loop = RenderLoop(
            sync: SyncController(clock: clock, shared: shared),
            shared: shared,
            queue: queue,
            presenter: StubPresenter(),
            latency: PresentationLatencyEstimator(),
            frameRate: Double(rate) / Double(seconds)
        )
        loop.setPipeline(StubPipeline())
        loop.setOverlays(overlays)
        if displayResample { loop.setCadence(Self.cadence(rate: rate, seconds: seconds, interval: interval)) }
        shared.playing.store(true, ordering: .relaxed)
        loop.activate()
    }

    var isLocked: Bool { shared.displayLock.isLocked }

    /// Whole refreshes of `interval` per frame of content at `rate` frames per `seconds` seconds.
    private static func cadence(rate: Int32, seconds: Int64, interval: Int64) -> DisplayCadence {
        let frameRate = FrameRate(rate, Int32(seconds))
        let top = 1e9 / Double(interval)
        let refreshes = (top / frameRate.perSecond).rounded()
        return DisplayCadence(
            refreshes: Int(refreshes), frames: 1, speed: top / refreshes / frameRate.perSecond, refreshRate: top, frameRate: frameRate, rate: 1
        )
    }

    deinit {
        refill?.cancel()
    }

    /// Vsync `index`. Iterations outrun the wall clock, so pushing out the fallback costs only the clock read, not the
    /// timer update of every other vsync.
    func vsync(_ index: Int) {
        let time = HostTime(nanoseconds: UInt64(Int64(index) * interval))
        loop.vsync(VSyncTiming(targetTime: time, presentationTime: time, interval: interval))
    }

    /// `vsync`, with the virtual host clock at its time (display-resample).
    func vsyncSettingClock(_ index: Int) {
        manualClock?.set(HostTime(nanoseconds: UInt64(Int64(index) * interval)))
        vsync(index)
    }

    private static func makeOverlay() -> OverlayFrame {
        let target = OverlayTarget(size: PixelSize(width: 1920, height: 1080), video: PixelRect(x: 0, y: 0, width: 1920, height: 1080))
        return OverlayFrame(
            image: makePixelBuffer(width: 640, height: 96, format: kCVPixelFormatType_32BGRA),
            rect: PixelRect(x: 640, y: 900, width: 640, height: 96),
            target: target
        )
    }
}

private final class StubPresenter: Presenter {
    let target = DisplayTarget(size: PixelSize(width: 1920, height: 1080), refreshRateRange: 60...60)
    func startVSync() {}
    func stopVSync() {}
    func setFrameRateRange(_ range: FrameRateRange) {}
    func apply(_ output: DisplayPlan.Output) {}
}

private final class StubPipeline: DisplayPipeline {
    func render(_ frame: VideoFrame, overlay: OverlayFrame?, for vsync: VSyncTiming) -> RenderResult {
        blackHole(frame.pts)
        return .committed
    }
}
