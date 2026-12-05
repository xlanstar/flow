@_spi(Benchmark) @testable import FlowMetal
import FlowDiagnostics
import FlowMedia
import FlowModuleAPI
import QuartzCore
import Synchronization
import Testing

/// Collects `OffscreenSurface` present callbacks.
final class PresentLog: Sendable {
    let count = Atomic<Int>(0)
    let gpuTimeSum = Atomic<UInt64>(0)
    let early = Atomic<Int>(0)

    func record(_ presentation: OffscreenPresentation) {
        count.wrappingAdd(1, ordering: .relaxed)
        gpuTimeSum.wrappingAdd(presentation.gpuTime, ordering: .relaxed)
        // The GPU cannot finish a frame before the vsync that rendered it.
        let rendered = presentation.frame.expectedTime.advanced(by: -100_000_000)
        if presentation.frame.presentedTime < rendered { early.wrappingAdd(1, ordering: .relaxed) }
    }
}

/// Sends a presenter to the Render thread.
private struct OffscreenBox: @unchecked Sendable {
    let presenter: OffscreenPresenter
}

/// Records the vsync interval the presenter reports; renders `frame` through `pipeline` when both are set.
private final class IntervalClient: PresenterClient, @unchecked Sendable {
    let vsyncs = Atomic<Int>(0)
    let interval = Atomic<Int64>(0)
    /// `Double` bits of the last `VSyncTiming.headroom`.
    let headroom = Atomic<UInt64>(0)
    let targetChanges = Atomic<Int>(0)
    /// The last `VSyncTiming.targetTime`, in nanoseconds.
    let target = Atomic<UInt64>(0)
    /// When the first callback ran, in nanoseconds.
    let firstCallback = Atomic<UInt64>(0)
    var pipeline: (any DisplayPipeline)?
    var frame: VideoFrame?

    func vsync(_ timing: VSyncTiming) {
        if vsyncs.load(ordering: .relaxed) == 0 { firstCallback.store(HostTime(machAbsoluteTime: mach_absolute_time()).nanoseconds, ordering: .relaxed) }
        vsyncs.wrappingAdd(1, ordering: .relaxed)
        if let pipeline, let frame { pipeline.render(frame, overlay: nil, for: timing) }
        interval.store(timing.interval, ordering: .relaxed)
        target.store(timing.targetTime.nanoseconds, ordering: .relaxed)
        headroom.store(timing.headroom.bitPattern, ordering: .relaxed)
    }

    func displayTargetDidChange() { targetChanges.wrappingAdd(1, ordering: .relaxed) }
    func frameDidPresent(_: PresentedFrame) {}
}

extension Metal4Tests {
    @Suite("OffscreenPresenter")
    @MainActor
    struct OffscreenPresenterTests {
        static let size = PixelSize(width: 160, height: 90)

        func make(
            _ client: any PresenterClient,
            refreshRate: Double = 60,
            headroom: Double = 1,
            log: PresentLog? = nil
        ) throws -> (OffscreenSurface, OffscreenPresenter) {
            let surface = OffscreenSurface(size: Self.size, refreshRate: refreshRate, headroom: headroom) { log?.record($0) }
            let made = try OffscreenPresenterFactory().make(surface.presentationSurface, client: client)
            let presenter = try #require(made as? OffscreenPresenter)
            return (surface, presenter)
        }

        @Test("Factory accepts only OffscreenSurface; the layer factory rejects it")
        func factoryMatchesSurface() throws {
            let factory = OffscreenPresenterFactory()
            #expect(throws: MetalError.unsupportedSurface) { try factory.make(PresentationSurface(CAMetalLayer()), client: RecordingClient()) }
            let surface = OffscreenSurface()
            #expect(throws: MetalError.unsupportedSurface) {
                try MetalLayerPresenterFactory().make(surface.presentationSurface, client: RecordingClient())
            }
            let presenter = try factory.make(surface.presentationSurface, client: RecordingClient())
            #expect(surface.presenter === presenter)
            #expect(presenter.target == DisplayTarget(size: PixelSize(width: 1920, height: 1080), refreshRateRange: 60...60))
        }

        @Test("Virtual vsync calls back on the Render thread at the refresh rate; stopVSync silences it (PERF-04)")
        func vsyncRunsAndStops() async throws {
            let client = IntervalClient()
            let (_, presenter) = try make(client, headroom: 4)
            let box = OffscreenBox(presenter: presenter)
            let thread = TestRenderThread()
            defer { thread.stop() }

            try await Task.sleep(for: .milliseconds(100))
            #expect(client.vsyncs.load(ordering: .relaxed) == 0, "No callbacks before startVSync")

            thread.perform { box.presenter.startVSync() }
            try await Task.sleep(for: .milliseconds(500))
            thread.perform { box.presenter.stopVSync() }
            try await Task.sleep(for: .milliseconds(50))
            let vsyncs = client.vsyncs.load(ordering: .relaxed)
            #expect((15...40).contains(vsyncs), "~30 callbacks in 0.5 s at 60 Hz, got \(vsyncs)")
            #expect(client.interval.load(ordering: .relaxed) == 16_666_666)
            #expect(Double(bitPattern: client.headroom.load(ordering: .relaxed)) == 4, "The virtual display stays at its headroom")
            #expect(presenter.statistics.snapshot().vsyncs == UInt64(vsyncs))

            try await Task.sleep(for: .milliseconds(300))
            #expect(client.vsyncs.load(ordering: .relaxed) == vsyncs)
        }

        @Test("Calls back at the preferred rate of the range the core chooses")
        func followsFrameRateRange() async throws {
            let client = IntervalClient()
            let (_, presenter) = try make(client)
            let box = OffscreenBox(presenter: presenter)
            let thread = TestRenderThread()
            defer { thread.stop() }

            thread.perform {
                box.presenter.setFrameRateRange(FrameRateRange(minimum: 30, maximum: 60, preferred: 30))
                box.presenter.startVSync()
            }
            try await Task.sleep(for: .milliseconds(500))
            #expect(client.interval.load(ordering: .relaxed) == 2 * 16_666_666, "Two refreshes")
            thread.perform { box.presenter.setFrameRateRange(FrameRateRange(minimum: 60, maximum: 60, preferred: 60)) }
            try await Task.sleep(for: .milliseconds(100))
            #expect(client.interval.load(ordering: .relaxed) == 16_666_666)
            thread.perform { box.presenter.stopVSync() }
            try await Task.sleep(for: .milliseconds(50))
        }

        @Test("Until a frame is committed, calls back at once and off the refresh grid, as MetalLayerPresenter's first-frame timer")
        func bringsTheFirstFrameAtOnce() async throws {
            let client = IntervalClient()
            let (_, presenter) = try make(client)
            let box = OffscreenBox(presenter: presenter)
            let thread = TestRenderThread()
            defer { thread.stop() }
            let refresh = UInt64(1e9 / 60)

            let started = HostTime(machAbsoluteTime: mach_absolute_time()).nanoseconds
            thread.perform { box.presenter.startVSync() }
            try await Task.sleep(for: .milliseconds(100))
            thread.perform { box.presenter.stopVSync() }
            let firstCallback = client.firstCallback.load(ordering: .relaxed)
            try #require(firstCallback > started, "No vsync within 100 ms")
            let delay = firstCallback - started
            // On the grid, the first callback comes at least one interval after the next refresh.
            #expect(delay < refresh, "\(delay) ns")
            let first = client.target.load(ordering: .relaxed)
            // Not a whole number of refreshes.
            try await Task.sleep(for: .milliseconds(25))
            thread.perform { box.presenter.startVSync() }
            try await Task.sleep(for: .milliseconds(100))
            thread.perform { box.presenter.stopVSync() }
            let restarted = client.target.load(ordering: .relaxed)
            #expect(restarted > first && (restarted - first) % refresh != 0, "\(restarted - first) ns")
            #expect(presenter.statistics.snapshot().framesCommitted == 0)
        }

        @Test("Once a frame is committed, keeps one refresh grid across a restart and a new interval, as a display's hardware vsync")
        func keepsTheRefreshGrid() async throws {
            let context = try requireContext()
            let client = IntervalClient()
            let (_, presenter) = try make(client)
            let source = PixelSize(width: 64, height: 32)
            let plan = makePlan(source: source, format: .nv12, color: .bt709, output: presenter.target.size)
            let connection = try connect(Metal4DisplayRuntime(context: context), presenter)
            client.pipeline = try connection.makePipeline(plan, nodes: [])
            presenter.apply(plan.output)
            client.frame = try makeFrame(makePixelBuffer(.nv12, range: .limited, size: source) { _, _ in YCbCr(y: 120, cb: 128, cr: 128) }, color: .bt709)
            let box = OffscreenBox(presenter: presenter)
            let thread = TestRenderThread()
            defer {
                connection.submitter.waitUntilIdle()
                thread.stop()
            }
            let refresh = UInt64(1e9 / 60)

            thread.perform { box.presenter.startVSync() }
            try await Task.sleep(for: .milliseconds(100))
            thread.perform { box.presenter.stopVSync() }
            let first = client.target.load(ordering: .relaxed)
            // Not a whole number of refreshes.
            try await Task.sleep(for: .milliseconds(25))
            thread.perform { box.presenter.startVSync() }
            try await Task.sleep(for: .milliseconds(100))
            let restarted = client.target.load(ordering: .relaxed)
            thread.perform { box.presenter.setFrameRateRange(FrameRateRange(minimum: 30, maximum: 60, preferred: 30)) }
            try await Task.sleep(for: .milliseconds(150))
            thread.perform { box.presenter.stopVSync() }
            let slower = client.target.load(ordering: .relaxed)
            #expect(client.interval.load(ordering: .relaxed) == Int64(2 * refresh))
            #expect(first > 0 && restarted > first && slower > restarted)
            #expect((restarted - first) % refresh == 0, "\(restarted - first) ns")
            #expect((slower - first) % refresh == 0, "\(slower - first) ns")
        }

        @Test(
            "Calls back every whole number of refreshes nearest the preferred rate, as a display link does",
            arguments: [(119.88, 120.0, 1), (23.976, 120, 5), (24, 120, 5), (60, 60, 1), (30, 60, 2), (240, 120, 1), (144, 120, 1)]
        )
        func snapsToRefreshes(preferred: Double, refreshRate: Double, refreshes: Int) {
            #expect(OffscreenPresenter.refreshes(per: preferred, refreshRate: refreshRate) == refreshes)
        }

        @Test("Renders each vsync into its targets and reports GPU completion as presentation")
        func rendersAndPresents() async throws {
            let context = try requireContext()
            let client = RenderingClient()
            let log = PresentLog()
            let (_, presenter) = try make(client, log: log)
            let source = PixelSize(width: 64, height: 32)
            let plan = makePlan(source: source, format: .nv12, color: .bt709, output: presenter.target.size)
            let connection = try connect(Metal4DisplayRuntime(context: context), presenter)
            client.pipeline = try connection.makePipeline(plan, nodes: [])
            presenter.apply(plan.output)
            client.frame = try makeFrame(makePixelBuffer(.nv12, range: .limited, size: source) { _, _ in YCbCr(y: 120, cb: 128, cr: 128) }, color: .bt709)

            let box = OffscreenBox(presenter: presenter)
            let thread = TestRenderThread()
            defer { thread.stop() }
            thread.perform { box.presenter.startVSync() }
            try await Task.sleep(for: .milliseconds(300))
            thread.perform { box.presenter.stopVSync() }
            connection.submitter.waitUntilIdle()
            try await Task.sleep(for: .milliseconds(100))

            let statistics = presenter.statistics.snapshot()
            #expect(client.offThreadVSyncs.load(ordering: .relaxed) == 0)
            #expect(statistics.framesCommitted > 5)
            #expect(statistics.framesPresented == statistics.framesCommitted)
            #expect(client.presented.load(ordering: .relaxed) == Int(statistics.framesPresented))
            #expect(log.count.load(ordering: .relaxed) == Int(statistics.framesPresented))
            #expect(log.gpuTimeSum.load(ordering: .relaxed) > 0)
            #expect(log.early.load(ordering: .relaxed) == 0)
            #expect(connection.statistics.surfaceMismatches == 0, "Samples the decoder's IOSurface")
        }

        @Test("The plan's bgr10a2Unorm format switches the targets")
        func appliesOutputFormat() async throws {
            let context = try requireContext()
            let client = RenderingClient()
            let (_, presenter) = try make(client)
            let color = ColorInfo(primaries: .bt2020, transfer: .bt709, matrix: .bt2020NCL, range: .limited, chromaLocation: .left)
            let source = PixelSize(width: 64, height: 32)
            let plan = makePlan(source: source, format: .p010, color: color, output: presenter.target.size, outputFormat: .bgr10a2Unorm)
            let connection = try connect(Metal4DisplayRuntime(context: context), presenter)
            client.pipeline = try connection.makePipeline(plan, nodes: [])
            presenter.apply(plan.output)
            client.frame = try makeFrame(makePixelBuffer(.p010, range: .limited, size: source) { _, _ in YCbCr(y: 500, cb: 512, cr: 512) }, color: color)
            #expect(presenter.drawableFormat == .bgr10a2Unorm)

            let box = OffscreenBox(presenter: presenter)
            let thread = TestRenderThread()
            defer { thread.stop() }
            thread.perform { box.presenter.startVSync() }
            try await Task.sleep(for: .milliseconds(200))
            thread.perform { box.presenter.stopVSync() }
            connection.submitter.waitUntilIdle()
            try await Task.sleep(for: .milliseconds(100))
            #expect(presenter.statistics.snapshot().framesPresented > 0)
        }

        @Test("Without a virtual vsync: renders on the caller's thread, and a new format takes effect at the next frame")
        func manualRendersAndSwitchesFormat() throws {
            let context = try requireContext()
            let source = PixelSize(width: 64, height: 32)
            let color = ColorInfo(primaries: .bt2020, transfer: .bt709, matrix: .bt2020NCL, range: .limited, chromaLocation: .left)
            let sdr = makePlan(source: source, format: .p010, color: color, output: Self.size)
            let presenter = OffscreenPresenter(size: Self.size)
            let connection = try connect(Metal4DisplayRuntime(context: context), presenter)
            let frame = try makeFrame(makePixelBuffer(.p010, range: .limited, size: source) { _, _ in YCbCr(y: 500, cb: 512, cr: 512) }, color: color)
            presenter.startVSync()
            #expect(presenter.statistics.snapshot().vsyncs == 0)

            try connection.makePipeline(sdr, nodes: []).render(frame, overlay: nil, for: vsync())
            #expect(presenter.lastTarget?.pixelFormat == .bgra8Unorm)
            var ten = makePlan(source: source, format: .p010, color: color, output: Self.size, outputFormat: .bgr10a2Unorm)
            ten.output.pixelFormat = .bgr10a2Unorm
            let pipeline = try connection.makePipeline(ten, nodes: [])
            presenter.apply(ten.output)
            pipeline.render(frame, overlay: nil, for: vsync())
            #expect(presenter.lastTarget?.pixelFormat == .bgr10a2Unorm)
            #expect(presenter.waitUntilIdle())
            #expect(presenter.statistics.snapshot().framesPresented == 2)
            #expect(connection.statistics.framesSkipped == 0)
        }
    }
}
